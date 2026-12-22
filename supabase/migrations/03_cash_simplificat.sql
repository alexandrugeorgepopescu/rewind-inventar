-- ============================================================================
-- MIGRATION 03: NUMERAR SIMPLIFICAT (3 butoane pentru bariste)
-- Se rulează O DATĂ în Supabase → SQL Editor, după 01_cash_module.sql.
-- Este idempotentă (se poate rula din nou) și păstrează toate datele existente.
-- `record_cash_movement` rămâne exact cum este: telefoanele cu versiunea veche merg în continuare.
-- ============================================================================

BEGIN;

-- 1. COLOANE NOI ------------------------------------------------------------
ALTER TABLE public.cash_movements
    ADD COLUMN IF NOT EXISTS counterparty_id UUID REFERENCES public.angajati(id), -- cine primește banii
    ADD COLUMN IF NOT EXISTS closing_id   UUID,        -- leagă rândurile unei închideri
    ADD COLUMN IF NOT EXISTS closing_date DATE,        -- ziua închisă
    ADD COLUMN IF NOT EXISTS client_ref   UUID,        -- protecție la dublu-tap / internet slab
    ADD COLUMN IF NOT EXISTS voided_at    TIMESTAMPTZ, -- anulare = marcaj; rândul rămâne în registru
    ADD COLUMN IF NOT EXISTS voided_by    UUID REFERENCES public.angajati(id),
    ADD COLUMN IF NOT EXISTS void_reason  TEXT;

ALTER TABLE public.facturi
    ADD COLUMN IF NOT EXISTS cash_movement_id UUID REFERENCES public.cash_movements(id);

-- Miroslava închide la 21:00 (se corectează doar dacă a rămas ora veche, 19:30)
UPDATE public.locations SET close_hour_mon_sat = '21:00' WHERE id = 'Miroslava' AND close_hour_mon_sat = '19:30';
UPDATE public.locations SET close_hour_sun     = '21:00' WHERE id = 'Miroslava' AND close_hour_sun     = '19:30';

-- 2. TIPURI: + 'plata' (din SEIF sau CASĂ), + 'mutare_seif_casa' (rest) ------
ALTER TABLE public.cash_movements DROP CONSTRAINT IF EXISTS cash_movements_type_check;
ALTER TABLE public.cash_movements ADD CONSTRAINT cash_movements_type_check CHECK (type IN (
    'numarare', 'incasare_numerar', 'mutare_casa_seif', 'mutare_seif_casa',
    'plata', 'plata_din_casa', 'ridicare_seif', 'fond_casa', 'corectie'
));

CREATE UNIQUE INDEX IF NOT EXISTS uq_cash_client_ref
    ON public.cash_movements (client_ref) WHERE client_ref IS NOT NULL;

-- O singură închidere valabilă pe locație și zi
CREATE UNIQUE INDEX IF NOT EXISTS uq_cash_one_closing_per_day
    ON public.cash_movements (location_id, closing_date)
    WHERE type = 'numarare' AND pocket = 'casa' AND closing_id IS NOT NULL AND voided_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_cash_closing_id
    ON public.cash_movements (closing_id) WHERE closing_id IS NOT NULL;

-- 3. SCRIEREA SE FACE DOAR PRIN FUNCȚII -------------------------------------
-- Politica veche permitea inserarea directă în tabel, ocolind verificarea PIN-ului.
DROP POLICY IF EXISTS "cash_movements_insert_staff_anon" ON public.cash_movements;
REVOKE INSERT, UPDATE, DELETE ON public.cash_movements FROM anon;

-- 4. SOLDUL ignoră rândurile anulate ----------------------------------------
CREATE OR REPLACE FUNCTION public.cash_balance(p_location TEXT, p_pocket TEXT)
RETURNS TABLE (
    location_id TEXT, pocket TEXT, theoretical_balance NUMERIC(12,2),
    last_count_amount NUMERIC(12,2), last_count_at TIMESTAMPTZ,
    last_count_by UUID, last_count_by_name TEXT, last_count_diff NUMERIC(12,2)
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_amount NUMERIC(12,2);
    v_at     TIMESTAMPTZ;
    v_by     UUID;
    v_name   TEXT;
    v_diff   NUMERIC(12,2);
    v_delta  NUMERIC(12,2);
BEGIN
    SELECT cm.amount, cm.created_at, cm.created_by, a.nume, cm.diff
    INTO v_amount, v_at, v_by, v_name, v_diff
    FROM public.cash_movements cm
    LEFT JOIN public.angajati a ON a.id = cm.created_by
    WHERE cm.location_id = p_location AND cm.pocket = p_pocket
      AND cm.type = 'numarare' AND cm.voided_at IS NULL
    ORDER BY cm.created_at DESC, cm.id DESC
    LIMIT 1;

    SELECT COALESCE(SUM(cm.signed_amount), 0) INTO v_delta
    FROM public.cash_movements cm
    WHERE cm.location_id = p_location AND cm.pocket = p_pocket
      AND cm.type <> 'numarare' AND cm.voided_at IS NULL
      AND (v_at IS NULL OR cm.created_at > v_at);

    RETURN QUERY SELECT p_location, p_pocket,
        ROUND(COALESCE(v_amount, 0) + v_delta, 2)::NUMERIC(12,2),
        v_amount, v_at, v_by, v_name, v_diff;
END;
$$;

-- 5. AM PLĂTIT (din SEIF sau din CASĂ) ---------------------------------------
CREATE OR REPLACE FUNCTION public.cash_pay(
    p_user_id UUID, p_pin TEXT, p_location_id TEXT,
    p_pocket TEXT, p_amount NUMERIC, p_category TEXT,
    p_note TEXT DEFAULT NULL, p_photo_path TEXT DEFAULT NULL,
    p_furnizor TEXT DEFAULT NULL,      -- completat = e factură și apare singură și în tab-ul Facturi
    p_client_ref UUID DEFAULT NULL
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_id UUID;
    v_name TEXT;
    v_new NUMERIC(12,2);
    v_amount NUMERIC(12,2) := ROUND(p_amount, 2);
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Autentificare invalidă.';
    END IF;
    PERFORM 1 FROM public.locations WHERE id = p_location_id AND active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Locație necunoscută: %', p_location_id; END IF;
    IF p_pocket IS NULL OR p_pocket NOT IN ('seif', 'casa') THEN
        RAISE EXCEPTION 'Alege de unde ai plătit: SEIF sau CASĂ.';
    END IF;
    IF COALESCE(v_amount, 0) <= 0 THEN RAISE EXCEPTION 'Suma trebuie să fie mai mare ca 0.'; END IF;
    IF COALESCE(trim(p_category), '') = '' THEN RAISE EXCEPTION 'Alege pentru ce ai plătit.'; END IF;
    IF COALESCE(trim(p_furnizor), '') <> '' AND COALESCE(p_photo_path, '') = '' THEN
        RAISE EXCEPTION 'La factură este nevoie de poză.';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('cash:' || p_location_id));

    IF p_client_ref IS NOT NULL THEN
        SELECT id INTO v_id FROM public.cash_movements WHERE client_ref = p_client_ref;
        IF FOUND THEN RETURN jsonb_build_object('ok', true, 'id', v_id, 'duplicate', true); END IF;
    END IF;

    INSERT INTO public.cash_movements
        (location_id, created_by, pocket, type, amount, signed_amount, category, note, photo_path, client_ref)
    VALUES
        (p_location_id, p_user_id, p_pocket, 'plata', v_amount, -v_amount,
         trim(p_category), NULLIF(trim(p_note), ''), p_photo_path, p_client_ref)
    RETURNING id INTO v_id;

    IF COALESCE(trim(p_furnizor), '') <> '' THEN
        SELECT nume INTO v_name FROM public.angajati WHERE id = p_user_id;
        INSERT INTO public.facturi (furnizor, poza_url, adaugat_de, locatie, valoare, cash_movement_id)
        VALUES (trim(p_furnizor), p_photo_path, v_name, p_location_id, v_amount, v_id);
    END IF;

    SELECT theoretical_balance INTO v_new FROM public.cash_balance(p_location_id, p_pocket);
    RETURN jsonb_build_object('ok', true, 'id', v_id, 'pocket', p_pocket,
        'balance', v_new, 'negative_alert', v_new < 0);
END;
$$;

-- 6. ÎNCHID ZIUA (un singur formular, o singură tranzacție) -------------------
-- p_preview = true → calculează diferența fără să salveze nimic.
CREATE OR REPLACE FUNCTION public.cash_close_day(
    p_user_id UUID, p_pin TEXT, p_location_id TEXT,
    p_z_cash NUMERIC,                  -- linia NUMERAR de pe raportul Z
    p_to_safe NUMERIC,                 -- cât pune acum în seif
    p_left_in_till NUMERIC,            -- cât a rămas, numărat, în casă
    p_safe_counted NUMERIC DEFAULT NULL, -- opțional: seiful numărat, după ce a pus banii
    p_business_date DATE DEFAULT NULL, -- implicit azi; ieri, dacă s-a uitat
    p_note TEXT DEFAULT NULL,
    p_preview BOOLEAN DEFAULT false
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_today DATE := (now() AT TIME ZONE 'Europe/Bucharest')::date;
    v_date DATE := COALESCE(p_business_date, (now() AT TIME ZONE 'Europe/Bucharest')::date);
    v_loc public.locations%ROWTYPE;
    v_till RECORD;
    v_safe RECORD;
    v_z NUMERIC(12,2) := ROUND(p_z_cash, 2);
    v_move NUMERIC(12,2) := ROUND(p_to_safe, 2);
    v_left NUMERIC(12,2) := ROUND(p_left_in_till, 2);
    v_sc NUMERIC(12,2) := ROUND(p_safe_counted, 2);
    v_first BOOLEAN;
    v_expected NUMERIC(12,2);
    v_diff NUMERIC(12,2);
    v_safe_after NUMERIC(12,2);
    v_safe_diff NUMERIC(12,2);
    v_closing UUID := gen_random_uuid();
    v_pair UUID := gen_random_uuid();
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Autentificare invalidă.';
    END IF;
    SELECT * INTO v_loc FROM public.locations WHERE id = p_location_id AND active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Locație necunoscută: %', p_location_id; END IF;
    IF v_z IS NULL OR v_move IS NULL OR v_left IS NULL THEN
        RAISE EXCEPTION 'Completează toate cele 3 sume (scrie 0 unde este cazul).';
    END IF;
    IF v_z < 0 OR v_move < 0 OR v_left < 0 OR COALESCE(v_sc, 0) < 0 THEN
        RAISE EXCEPTION 'Sumele trebuie să fie pozitive.';
    END IF;
    IF v_date NOT IN (v_today, v_today - 1) THEN
        RAISE EXCEPTION 'Poți închide doar ziua de azi sau de ieri.';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('cash:' || p_location_id));

    IF EXISTS (SELECT 1 FROM public.cash_movements
               WHERE location_id = p_location_id AND closing_date = v_date
                 AND closing_id IS NOT NULL AND voided_at IS NULL) THEN
        RAISE EXCEPTION 'Ziua este deja închisă la această locație. Pentru modificare apasă „Refă închiderea”.';
    END IF;

    SELECT * INTO v_till FROM public.cash_balance(p_location_id, 'casa');
    SELECT * INTO v_safe FROM public.cash_balance(p_location_id, 'seif');

    v_first := v_till.last_count_at IS NULL;             -- prima închidere = punct de pornire
    v_expected := v_till.theoretical_balance + v_z - v_move;
    v_diff := CASE WHEN v_first THEN 0 ELSE v_left - v_expected END;
    v_safe_after := v_safe.theoretical_balance + v_move;
    IF v_sc IS NOT NULL THEN
        v_safe_diff := CASE WHEN v_safe.last_count_at IS NULL THEN 0 ELSE v_sc - v_safe_after END;
        v_safe_after := v_sc;
    END IF;

    IF NOT p_preview THEN
        IF v_z > 0 THEN
            INSERT INTO public.cash_movements
                (location_id, created_by, pocket, type, amount, signed_amount, note, closing_id, closing_date)
            VALUES (p_location_id, p_user_id, 'casa', 'incasare_numerar', v_z, v_z,
                    'Numerar din Z', v_closing, v_date);
        END IF;
        IF v_move > 0 THEN
            INSERT INTO public.cash_movements
                (location_id, created_by, pocket, type, amount, signed_amount, note, related_id, closing_id, closing_date)
            VALUES
                (p_location_id, p_user_id, 'casa', 'mutare_casa_seif', v_move, -v_move, 'Pus în seif la închidere', v_pair, v_closing, v_date),
                (p_location_id, p_user_id, 'seif', 'mutare_casa_seif', v_move,  v_move, 'Pus în seif la închidere', v_pair, v_closing, v_date);
        END IF;
        INSERT INTO public.cash_movements
            (location_id, created_by, pocket, type, amount, signed_amount, diff, note, closing_id, closing_date)
        VALUES (p_location_id, p_user_id, 'casa', 'numarare', v_left, 0, v_diff,
                NULLIF(trim(p_note), ''), v_closing, v_date);
        IF v_sc IS NOT NULL THEN
            INSERT INTO public.cash_movements
                (location_id, created_by, pocket, type, amount, signed_amount, diff, closing_id, closing_date)
            VALUES (p_location_id, p_user_id, 'seif', 'numarare', v_sc, 0, v_safe_diff, v_closing, v_date);
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'ok', true, 'preview', p_preview, 'first_count', v_first,
        'closing_id', CASE WHEN p_preview THEN NULL ELSE v_closing END,
        'closing_date', v_date, 'z_cash', v_z, 'to_safe', v_move, 'left_in_till', v_left,
        'diff', v_diff, 'safe_diff', v_safe_diff, 'seif_balance', v_safe_after,
        'diff_alert', ABS(v_diff) > v_loc.cash_diff_threshold
                      OR ABS(COALESCE(v_safe_diff, 0)) > v_loc.cash_diff_threshold,
        'pickup_alert', v_safe_after >= v_loc.safe_pickup_threshold,
        'diff_threshold', v_loc.cash_diff_threshold,
        'pickup_threshold', v_loc.safe_pickup_threshold);
END;
$$;

-- 7. AM PREDAT BANI (pornește de la baristă SAU de la admin) -------------------
-- Dacă ambii înregistrează aceeași predare, a doua devine confirmare: suma scade o singură dată.
CREATE OR REPLACE FUNCTION public.cash_handover(
    p_user_id UUID, p_pin TEXT, p_location_id TEXT,
    p_recipient_id UUID, p_amount NUMERIC,
    p_category TEXT DEFAULT NULL, p_note TEXT DEFAULT NULL,
    p_client_ref UUID DEFAULT NULL
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_id UUID;
    v_new NUMERIC(12,2);
    v_amount NUMERIC(12,2) := ROUND(p_amount, 2);
    v_recipient TEXT;
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Autentificare invalidă.';
    END IF;
    PERFORM 1 FROM public.locations WHERE id = p_location_id AND active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Locație necunoscută: %', p_location_id; END IF;
    IF COALESCE(v_amount, 0) <= 0 THEN RAISE EXCEPTION 'Suma trebuie să fie mai mare ca 0.'; END IF;

    SELECT a.nume INTO v_recipient FROM public.angajati a
    WHERE a.id = p_recipient_id AND public.is_rewind_admin(a.id, a.pin);
    IF NOT FOUND THEN RAISE EXCEPTION 'Banii se predau doar către un administrator.'; END IF;

    PERFORM pg_advisory_xact_lock(hashtext('cash:' || p_location_id));

    IF p_client_ref IS NOT NULL THEN
        SELECT id INTO v_id FROM public.cash_movements WHERE client_ref = p_client_ref;
        IF FOUND THEN RETURN jsonb_build_object('ok', true, 'id', v_id, 'duplicate', true); END IF;
    END IF;

    -- Aceeași predare, deja înregistrată de cealaltă persoană?
    SELECT cm.id INTO v_id FROM public.cash_movements cm
    WHERE cm.location_id = p_location_id AND cm.type = 'ridicare_seif'
      AND cm.voided_at IS NULL AND cm.confirmed_at IS NULL
      AND cm.amount = v_amount
      AND COALESCE(cm.counterparty_id, cm.created_by) = p_recipient_id
      AND cm.created_by <> p_user_id
      AND (cm.created_by = p_recipient_id OR p_user_id = p_recipient_id)
      AND cm.created_at > now() - interval '12 hours'
    ORDER BY cm.created_at DESC LIMIT 1;

    IF FOUND THEN
        UPDATE public.cash_movements SET confirmed_by = p_user_id, confirmed_at = now() WHERE id = v_id;
        SELECT theoretical_balance INTO v_new FROM public.cash_balance(p_location_id, 'seif');
        RETURN jsonb_build_object('ok', true, 'id', v_id, 'matched', true, 'seif_balance', v_new);
    END IF;

    INSERT INTO public.cash_movements
        (location_id, created_by, pocket, type, amount, signed_amount, category, note, counterparty_id, client_ref)
    VALUES
        (p_location_id, p_user_id, 'seif', 'ridicare_seif', v_amount, -v_amount,
         COALESCE(NULLIF(trim(p_category), ''), 'Predare către ' || v_recipient),
         NULLIF(trim(p_note), ''), p_recipient_id, p_client_ref)
    RETURNING id INTO v_id;

    SELECT theoretical_balance INTO v_new FROM public.cash_balance(p_location_id, 'seif');
    RETURN jsonb_build_object('ok', true, 'id', v_id, 'matched', false,
        'recipient', v_recipient, 'seif_balance', v_new, 'negative_alert', v_new < 0);
END;
$$;

-- Confirmarea o face întotdeauna CEALALTĂ persoană
CREATE OR REPLACE FUNCTION public.confirm_cash_pickup(p_user_id UUID, p_pin TEXT, p_movement_id UUID)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_row public.cash_movements%ROWTYPE;
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Autentificare invalidă.';
    END IF;
    SELECT * INTO v_row FROM public.cash_movements WHERE id = p_movement_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Mișcarea nu există.'; END IF;
    IF v_row.type <> 'ridicare_seif' THEN RAISE EXCEPTION 'Doar predările de bani se confirmă.'; END IF;
    IF v_row.voided_at IS NOT NULL THEN RAISE EXCEPTION 'Predarea a fost anulată.'; END IF;
    IF v_row.confirmed_at IS NOT NULL THEN
        RETURN jsonb_build_object('ok', true, 'already_confirmed', true, 'confirmed_at', v_row.confirmed_at);
    END IF;
    IF v_row.created_by = p_user_id THEN
        RAISE EXCEPTION 'Confirmarea o face cealaltă persoană.';
    END IF;
    IF v_row.counterparty_id IS NOT NULL AND v_row.counterparty_id <> v_row.created_by
       AND v_row.counterparty_id <> p_user_id THEN
        RAISE EXCEPTION 'Confirmă doar persoana care a primit banii.';
    END IF;
    UPDATE public.cash_movements SET confirmed_by = p_user_id, confirmed_at = now() WHERE id = p_movement_id;
    RETURN jsonb_build_object('ok', true, 'confirmed_by', p_user_id, 'confirmed_at', now());
END;
$$;

-- 8. REST DIN SEIF ÎN CASĂ (scade seiful și crește casa) -----------------------
CREATE OR REPLACE FUNCTION public.cash_change_from_safe(
    p_user_id UUID, p_pin TEXT, p_location_id TEXT, p_amount NUMERIC, p_client_ref UUID DEFAULT NULL
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_pair UUID := gen_random_uuid();
    v_amount NUMERIC(12,2) := ROUND(p_amount, 2);
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Autentificare invalidă.';
    END IF;
    PERFORM 1 FROM public.locations WHERE id = p_location_id AND active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Locație necunoscută: %', p_location_id; END IF;
    IF COALESCE(v_amount, 0) <= 0 THEN RAISE EXCEPTION 'Suma trebuie să fie mai mare ca 0.'; END IF;

    PERFORM pg_advisory_xact_lock(hashtext('cash:' || p_location_id));
    IF p_client_ref IS NOT NULL AND EXISTS
       (SELECT 1 FROM public.cash_movements WHERE client_ref = p_client_ref) THEN
        RETURN jsonb_build_object('ok', true, 'duplicate', true);
    END IF;

    INSERT INTO public.cash_movements
        (location_id, created_by, pocket, type, amount, signed_amount, note, related_id, client_ref)
    VALUES
        (p_location_id, p_user_id, 'seif', 'mutare_seif_casa', v_amount, -v_amount, 'Rest din seif în casă', v_pair, p_client_ref),
        (p_location_id, p_user_id, 'casa', 'mutare_seif_casa', v_amount,  v_amount, 'Rest din seif în casă', v_pair, NULL);
    RETURN jsonb_build_object('ok', true, 'related_id', v_pair);
END;
$$;

-- 9. ANULEAZĂ (greșeală de tastare) -------------------------------------------
-- Rândul rămâne în registru, tăiat, cu cine și când. Suma iese din sold.
-- Barista: doar ce a scris ea, în aceeași zi, înainte de următoarea numărare. Adminul: orice, cu motiv.
-- O închidere sau o mutare se anulează întreagă.
CREATE OR REPLACE FUNCTION public.cash_void(
    p_user_id UUID, p_pin TEXT, p_movement_id UUID, p_reason TEXT DEFAULT NULL
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_row public.cash_movements%ROWTYPE;
    v_ids UUID[];
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Autentificare invalidă.';
    END IF;
    SELECT * INTO v_row FROM public.cash_movements WHERE id = p_movement_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Mișcarea nu există.'; END IF;

    PERFORM pg_advisory_xact_lock(hashtext('cash:' || v_row.location_id));
    SELECT * INTO v_row FROM public.cash_movements WHERE id = p_movement_id;
    IF v_row.voided_at IS NOT NULL THEN RETURN jsonb_build_object('ok', true, 'already_voided', true); END IF;

    SELECT array_agg(id) INTO v_ids FROM public.cash_movements
    WHERE id = v_row.id
       OR (v_row.closing_id IS NOT NULL AND closing_id = v_row.closing_id)
       OR (v_row.closing_id IS NULL AND v_row.related_id IS NOT NULL AND related_id = v_row.related_id);

    IF public.is_rewind_admin(p_user_id, p_pin) THEN
        IF v_row.created_by <> p_user_id AND COALESCE(trim(p_reason), '') = '' THEN
            RAISE EXCEPTION 'Scrie motivul anulării.';
        END IF;
    ELSE
        IF v_row.created_by <> p_user_id THEN
            RAISE EXCEPTION 'Poți anula doar ce ai înregistrat tu.';
        END IF;
        IF (v_row.created_at AT TIME ZONE 'Europe/Bucharest')::date
           <> (now() AT TIME ZONE 'Europe/Bucharest')::date THEN
            RAISE EXCEPTION 'Anularea se face în aceeași zi. Scrie-i unui administrator.';
        END IF;
        IF v_row.confirmed_at IS NOT NULL THEN
            RAISE EXCEPTION 'Predarea este deja confirmată. Scrie-i unui administrator.';
        END IF;
        IF EXISTS (
            SELECT 1 FROM public.cash_movements c
            JOIN public.cash_movements m ON m.id = ANY(v_ids) AND m.pocket = c.pocket
            WHERE c.location_id = v_row.location_id AND c.type = 'numarare'
              AND c.voided_at IS NULL AND c.id <> ALL(v_ids) AND c.created_at > m.created_at
        ) THEN
            RAISE EXCEPTION 'Banii au fost deja numărați după această mișcare. Refă întâi închiderea.';
        END IF;
    END IF;

    UPDATE public.cash_movements
    SET voided_at = now(), voided_by = p_user_id, void_reason = NULLIF(trim(p_reason), '')
    WHERE id = ANY(v_ids);

    -- copia creată automat în Facturi; poza și rândul din registru rămân
    DELETE FROM public.facturi WHERE cash_movement_id = ANY(v_ids);

    RETURN jsonb_build_object('ok', true, 'voided', cardinality(v_ids));
END;
$$;

-- 10. VIEW ADMIN: aceleași coloane, plus 5 noi la final -------------------------
CREATE OR REPLACE VIEW public.v_cash_admin_summary AS
WITH t AS (
    SELECT (now() AT TIME ZONE 'Europe/Bucharest')::date AS d,
           (date_trunc('day', now() AT TIME ZONE 'Europe/Bucharest') AT TIME ZONE 'Europe/Bucharest') AS start_today
), azi AS (
    SELECT cm.location_id,
        SUM(cm.amount) FILTER (WHERE cm.type = 'incasare_numerar' AND COALESCE(cm.closing_date, t.d) = t.d) AS incasat,
        SUM(cm.amount) FILTER (WHERE cm.type IN ('plata', 'plata_din_casa')) AS plati,
        SUM(cm.amount) FILTER (WHERE cm.type = 'ridicare_seif') AS predat
    FROM public.cash_movements cm CROSS JOIN t
    WHERE cm.voided_at IS NULL AND cm.created_at >= t.start_today
    GROUP BY cm.location_id
)
SELECT
    l.id AS location_id, l.label, l.short_label, l.close_hour_mon_sat, l.close_hour_sun,
    l.cash_diff_threshold, l.safe_pickup_threshold,
    sb.theoretical_balance AS seif_balance, sb.last_count_amount AS seif_last_count,
    sb.last_count_at AS seif_last_count_at, sb.last_count_by_name AS seif_last_count_by,
    sb.last_count_diff AS seif_last_diff,
    cb.theoretical_balance AS casa_balance, cb.last_count_amount AS casa_last_count,
    cb.last_count_at AS casa_last_count_at, cb.last_count_by_name AS casa_last_count_by,
    cb.last_count_diff AS casa_last_diff,
    ROUND(COALESCE(sb.theoretical_balance, 0) + COALESCE(cb.theoretical_balance, 0), 2) AS total_balance,
    COALESCE(azi.incasat, 0)::NUMERIC(12,2) AS incasat_azi,
    (COALESCE(azi.plati, 0) + COALESCE(azi.predat, 0))::NUMERIC(12,2) AS iesiri_azi,
    (SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.location_id = l.id AND cm.type = 'ridicare_seif'
        AND cm.confirmed_at IS NULL AND cm.voided_at IS NULL)::INT AS unconfirmed_pickups,
    (COALESCE(sb.last_count_at >= t.start_today, false)
     OR COALESCE(cb.last_count_at >= t.start_today, false)) AS counted_today,
    -- noi
    COALESCE(azi.plati, 0)::NUMERIC(12,2) AS plati_azi,
    COALESCE(azi.predat, 0)::NUMERIC(12,2) AS predat_azi,
    EXISTS (SELECT 1 FROM public.cash_movements c WHERE c.location_id = l.id
            AND c.closing_date = t.d AND c.closing_id IS NOT NULL AND c.voided_at IS NULL) AS closed_today,
    EXISTS (SELECT 1 FROM public.cash_movements c WHERE c.location_id = l.id
            AND c.closing_date = t.d - 1 AND c.closing_id IS NOT NULL AND c.voided_at IS NULL) AS closed_yesterday,
    (SELECT MAX(c.closing_date) FROM public.cash_movements c WHERE c.location_id = l.id
            AND c.closing_id IS NOT NULL AND c.voided_at IS NULL) AS last_closing_date
FROM public.locations l
CROSS JOIN t
LEFT JOIN azi ON azi.location_id = l.id
CROSS JOIN LATERAL public.cash_balance(l.id, 'seif') sb
CROSS JOIN LATERAL public.cash_balance(l.id, 'casa') cb
WHERE l.active = true;

-- 11. DREPTURI ------------------------------------------------------------------
GRANT SELECT ON public.v_cash_admin_summary TO anon;
GRANT EXECUTE ON FUNCTION public.cash_balance(TEXT, TEXT) TO anon;
GRANT EXECUTE ON FUNCTION public.cash_pay(UUID, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT, TEXT, TEXT, UUID) TO anon;
GRANT EXECUTE ON FUNCTION public.cash_close_day(UUID, TEXT, TEXT, NUMERIC, NUMERIC, NUMERIC, NUMERIC, DATE, TEXT, BOOLEAN) TO anon;
GRANT EXECUTE ON FUNCTION public.cash_handover(UUID, TEXT, TEXT, UUID, NUMERIC, TEXT, TEXT, UUID) TO anon;
GRANT EXECUTE ON FUNCTION public.confirm_cash_pickup(UUID, TEXT, UUID) TO anon;
GRANT EXECUTE ON FUNCTION public.cash_change_from_safe(UUID, TEXT, TEXT, NUMERIC, UUID) TO anon;
GRANT EXECUTE ON FUNCTION public.cash_void(UUID, TEXT, UUID, TEXT) TO anon;

COMMIT;

NOTIFY pgrst, 'reload schema';
