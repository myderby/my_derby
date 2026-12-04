-- Use the buyer's registered track for player purchases and auction wins.
CREATE OR REPLACE FUNCTION my_derby_private.buyer_home_meet(p_user uuid)
RETURNS text LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE
  v_meet text;
BEGIN
  SELECT CASE starting_region
    WHEN 'SEOUL' THEN '서울'
    WHEN 'BUSAN' THEN '부산경남'
    WHEN 'YEONGCHEON' THEN '영천'
    WHEN 'JEJU' THEN '영천'
  END INTO v_meet
  FROM my_derby.profiles WHERE user_id = p_user;
  IF v_meet IS NULL THEN
    RAISE EXCEPTION '마주 소속 경마장을 먼저 설정해주세요.';
  END IF;
  RETURN v_meet;
END;
$$;
REVOKE ALL ON FUNCTION my_derby_private.buyer_home_meet(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION my_derby.player_auction_bid(p_listing uuid, p_amount bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE u uuid:=auth.uid();w uuid;v_day int;
 l my_derby.market_listings%rowtype;h my_derby.horses%rowtype;
 prev my_derby.market_bids%rowtype; v_bid uuid;v_min bigint;
BEGIN
 IF u IS NULL THEN RAISE EXCEPTION 'LOGIN_REQUIRED' USING ERRCODE='42501';END IF;
 SELECT world_id INTO w FROM my_derby.profiles
 WHERE user_id=u AND initial_setup_complete;
 IF w IS NULL THEN RAISE EXCEPTION 'JOIN_WORLD_FIRST' USING ERRCODE='42501';END IF;
 PERFORM my_derby_private.buyer_home_meet(u);
 IF p_amount<50000 OR p_amount>20000000 THEN RAISE EXCEPTION 'BID_AMOUNT_INVALID';END IF;
 SELECT * INTO l FROM my_derby.market_listings WHERE id=p_listing FOR UPDATE;
 SELECT * INTO h FROM my_derby.horses WHERE id=l.horse_id FOR UPDATE;
 v_day:=(my_derby.world_clock(w)->>'gameDayStart')::int;
 IF l.id IS NULL OR l.sale_mode<>'AUCTION' OR l.status<>'ACTIVE'
 OR l.auction_end_game_day<=v_day
 OR h.world_id IS DISTINCT FROM w OR h.sale_state<>'AUCTION_LISTED'
 OR l.seller_user_id=u THEN RAISE EXCEPTION 'AUCTION_CLOSED_OR_INELIGIBLE';END IF;
 SELECT * INTO prev FROM my_derby.market_bids
 WHERE listing_id=l.id AND status='PENDING'
 ORDER BY bid_amount DESC,created_at DESC LIMIT 1 FOR UPDATE;
 v_min:=CASE WHEN prev.id IS NULL THEN l.asking_price
 ELSE prev.bid_amount+l.auction_min_increment END;
 IF p_amount<v_min THEN RAISE EXCEPTION 'BID_BELOW_REQUIRED_MINIMUM';END IF;
 -- A prior leading bid is refunded exactly once, including when a player
 -- increases their own bid. Wallet owner row locking serializes transfers.
 IF prev.id IS NOT NULL THEN
  PERFORM my_derby_private.wallet_mutate(prev.bidder_user_id,w,v_day,
    prev.bid_amount,'AUCTION_BID_REFUND','AUCTION_BID',prev.id);
  UPDATE my_derby.market_bids SET status='LOST' WHERE id=prev.id;
 END IF;
 INSERT INTO my_derby.market_bids(listing_id,bidder_user_id,bid_amount,status)
 VALUES(l.id,u,p_amount,'PENDING') RETURNING id INTO v_bid;
 PERFORM my_derby_private.wallet_mutate(u,w,v_day,-p_amount,
  'AUCTION_BID_HOLD','AUCTION_BID',v_bid);
 RETURN jsonb_build_object('status','LEADING','bidId',v_bid,
  'amount',p_amount,'auctionEndGameDay',l.auction_end_game_day);
END $function$;

CREATE OR REPLACE FUNCTION my_derby.player_market_buy(p_listing uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE u uuid:=auth.uid();w uuid;c jsonb;l my_derby.market_listings%rowtype;
 h my_derby.horses%rowtype; v_day int; v_fee bigint; v_wallet jsonb;v_npc uuid;
BEGIN
 IF u IS NULL THEN RAISE EXCEPTION 'LOGIN_REQUIRED' USING ERRCODE='42501';END IF;
 SELECT world_id INTO w FROM my_derby.profiles WHERE user_id=u AND initial_setup_complete;
 IF w IS NULL THEN RAISE EXCEPTION 'JOIN_WORLD_FIRST' USING ERRCODE='42501';END IF;
 SELECT * INTO l FROM my_derby.market_listings WHERE id=p_listing FOR UPDATE;
 IF NOT FOUND OR l.status<>'ACTIVE' OR l.sale_mode<>'FIXED' THEN RAISE EXCEPTION 'LISTING_NOT_AVAILABLE'; END IF;
 SELECT * INTO h FROM my_derby.horses WHERE id=l.horse_id FOR UPDATE;
 SELECT npc_owner_id INTO v_npc FROM my_derby.npc_market_listings WHERE listing_id=l.id;
 IF h.world_id<>w OR h.sale_state<>'AUCTION_LISTED'
 OR h.owner_user_id IS NOT DISTINCT FROM u OR
  (l.seller_user_id IS NOT NULL AND h.owner_user_id IS DISTINCT FROM l.seller_user_id)
 OR (l.seller_user_id IS NULL AND
  (h.owner_user_id IS NOT NULL OR h.npc_owner_id IS DISTINCT FROM v_npc))
 THEN RAISE EXCEPTION 'LISTING_OWNER_MISMATCH'; END IF;
 IF EXISTS(SELECT 1 FROM my_derby.race_entries e
 JOIN my_derby.races r ON r.id=e.race_id WHERE e.horse_id=h.id
 AND e.status IN('APPLIED','CONFIRMED') AND r.status IN('OPEN','RUNNING','CLOSED'))
 THEN RAISE EXCEPTION 'HORSE_ALREADY_RACING';END IF;
 c:=my_derby.world_clock(w);v_day:=(c->>'gameDayStart')::int;
 v_wallet:=my_derby_private.wallet_mutate(u,w,v_day,-l.asking_price,
  'HORSE_PURCHASE','MARKET',l.id);
 v_fee:=CASE WHEN l.seller_user_id IS NOT NULL OR v_npc IS NOT NULL THEN
  floor(l.asking_price * (SELECT amount FROM my_derby.economy_config
    WHERE key='MARKET_FEE_BASIS_POINTS')/10000.0)::bigint ELSE 0 END;
 IF l.seller_user_id IS NOT NULL THEN
  PERFORM my_derby_private.wallet_mutate(l.seller_user_id,w,v_day,
    l.asking_price-v_fee,'HORSE_SALE','MARKET',l.id);
 END IF;
 IF v_npc IS NOT NULL THEN
  UPDATE my_derby.npc_owner_wallets SET balance=balance+l.asking_price-v_fee,
   updated_at=now() WHERE npc_owner_id=v_npc;
 END IF;
 UPDATE my_derby.trainer_contracts SET status='ENDED',end_game_day=v_day
 WHERE horse_id=h.id AND status='ACTIVE';
 DELETE FROM my_derby.training_plans WHERE horse_id=h.id;
 UPDATE my_derby.trainer_applications SET status='WITHDRAWN'
   WHERE horse_id=h.id AND status='PENDING';
  UPDATE my_derby.horses SET owner_user_id=u, source_meet=my_derby_private.buyer_home_meet(u),npc_owner_id=NULL,
  sale_state='NOT_LISTED',location='OWNER_RANCH',race_entry_state='NONE'
 WHERE id=h.id;
 UPDATE my_derby.market_listings SET status='SOLD' WHERE id=l.id;
 INSERT INTO my_derby.market_sale_events(listing_id,horse_id,buyer_user_id,
  seller_user_id,amount,fee,game_day)
 VALUES(l.id,h.id,u,l.seller_user_id,l.asking_price,v_fee,v_day);
 IF v_npc IS NOT NULL THEN
  INSERT INTO my_derby.npc_market_trades(listing_id,horse_id,
   seller_npc_id,buyer_user_id,gross_amount,fee_amount,game_day)
  VALUES(l.id,h.id,v_npc,u,l.asking_price,v_fee,v_day);
 END IF;
 RETURN jsonb_build_object('status','SOLD','horseId',h.id,'name',h.name,
  'spent',l.asking_price,'balance',v_wallet->'balance');
END $function$;

CREATE OR REPLACE FUNCTION my_derby_private.settle_due_horse_auctions()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE l my_derby.market_listings%rowtype;bid my_derby.market_bids%rowtype;
 h my_derby.horses%rowtype;v_day int;v_fee bigint;v_n int:=0;
 v_sold int:=0;v_expired int:=0;
BEGIN
 FOR l IN SELECT m.* FROM my_derby.market_listings m
 JOIN my_derby.horses horse ON horse.id=m.horse_id
 JOIN my_derby.worlds w ON w.id=horse.world_id
 WHERE w.status='ACTIVE' AND m.sale_mode='AUCTION' AND m.status='ACTIVE'
  AND m.auction_end_game_day <= (my_derby.world_clock(w.id)->>'gameDayStart')::int
 ORDER BY m.auction_end_game_day,m.id FOR UPDATE OF m SKIP LOCKED
 LOOP
  SELECT * INTO h FROM my_derby.horses WHERE id=l.horse_id FOR UPDATE;
  v_day:=(my_derby.world_clock(h.world_id)->>'gameDayStart')::int;
  SELECT * INTO bid FROM my_derby.market_bids
   WHERE listing_id=l.id AND status='PENDING'
   ORDER BY bid_amount DESC,created_at DESC LIMIT 1 FOR UPDATE;
  IF bid.id IS NULL THEN
   UPDATE my_derby.market_listings SET status='EXPIRED' WHERE id=l.id;
   UPDATE my_derby.horses SET sale_state='NOT_LISTED' WHERE id=h.id;
   v_expired:=v_expired+1;v_n:=v_n+1;CONTINUE;
  END IF;
  v_fee:=floor(bid.bid_amount *
   (SELECT amount FROM my_derby.economy_config
      WHERE key='MARKET_FEE_BASIS_POINTS')/10000.0)::bigint;
  IF l.seller_user_id IS NOT NULL THEN
   PERFORM my_derby_private.wallet_mutate(l.seller_user_id,h.world_id,v_day,
     bid.bid_amount-v_fee,'HORSE_AUCTION_SALE','MARKET_AUCTION',l.id);
  END IF;
  UPDATE my_derby.trainer_contracts SET status='ENDED',end_game_day=v_day
   WHERE horse_id=h.id AND status='ACTIVE';
  -- Seller's training plan must not pass to the winning bidder.
  DELETE FROM my_derby.training_plans WHERE horse_id=h.id;
  UPDATE my_derby.trainer_applications SET status='WITHDRAWN'
   WHERE horse_id=h.id AND status='PENDING';
  UPDATE my_derby.horses SET owner_user_id=bid.bidder_user_id, source_meet=my_derby_private.buyer_home_meet(bid.bidder_user_id),
   npc_owner_id=NULL,sale_state='NOT_LISTED',
   race_entry_state='NONE',location='OWNER_RANCH' WHERE id=h.id;
  UPDATE my_derby.market_bids SET status='WON' WHERE id=bid.id;
  UPDATE my_derby.market_listings SET status='SOLD' WHERE id=l.id;
  INSERT INTO my_derby.market_sale_events(listing_id,horse_id,buyer_user_id,
   seller_user_id,amount,fee,game_day)
  VALUES(l.id,h.id,bid.bidder_user_id,l.seller_user_id,bid.bid_amount,v_fee,v_day)
  ON CONFLICT(listing_id) DO NOTHING;
  INSERT INTO my_derby.notifications(owner_user_id,category,title,body,payload)
  VALUES(bid.bidder_user_id,'MARKET','경주마 경매 낙찰',
   h.name||' 경매에서 낙찰됐습니다.',
   jsonb_build_object('listingId',l.id,'horseId',h.id,'price',bid.bid_amount));
  v_n:=v_n+1;v_sold:=v_sold+1;
 END LOOP;
 RETURN jsonb_build_object('status','OK','settled',v_n,'sold',v_sold,'expired',v_expired);
END $function$;
