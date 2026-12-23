-- ============================================================================
-- REWIND v10: UN SINGUR FIȘIER, TOTUL INCLUS
-- Conține: Numerar simplificat (03) + autentificare cu sesiune + comenzi, recepție, încasări.
-- Se rulează o dată în Supabase → SQL Editor → Run. Merge și dacă 03 a fost deja rulat.
-- Datele existente rămân. Telefoanele cu versiunea veche lucrează în continuare.
-- ============================================================================
BEGIN;

-- PARTEA 1: NUMERAR ----------------------------------------------------------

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


-- PARTEA 2: AUTENTIFICARE CU SESIUNE -----------------------------------------

-- Sesiunile de pe telefoane (în bază stă doar amprenta codului, nu codul)
CREATE TABLE IF NOT EXISTS public.app_sessions (
    token_hash BYTEA PRIMARY KEY,
    angajat_id UUID NOT NULL REFERENCES public.angajati(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at TIMESTAMPTZ NOT NULL DEFAULT now() + interval '180 days'
);
CREATE TABLE IF NOT EXISTS public.app_login_attempts (
    angajat_id UUID NOT NULL,
    at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_app_login_attempts ON public.app_login_attempts (angajat_id, at);
ALTER TABLE public.app_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_login_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.app_sessions, public.app_login_attempts FROM PUBLIC, anon, authenticated;

-- Cine face cererea? Aplicația trimite codul sesiunii în antetul x-client-info: "rewind/<cod>"
CREATE OR REPLACE FUNCTION public.app_token_hash()
RETURNS BYTEA LANGUAGE sql STABLE SET search_path = public
AS $$
    SELECT sha256(convert_to(t, 'UTF8')) FROM (
        SELECT substring(NULLIF(current_setting('request.headers', true), '')::json ->> 'x-client-info' FROM 'rewind/([0-9a-f]{64})') AS t
    ) x WHERE t IS NOT NULL;
$$;

CREATE OR REPLACE FUNCTION public.app_uid()
RETURNS UUID LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT s.angajat_id FROM public.app_sessions s
    JOIN public.angajati a ON a.id = s.angajat_id AND a.activ
    WHERE s.token_hash = public.app_token_hash() AND s.expires_at > now();
$$;

CREATE OR REPLACE FUNCTION public.app_is_admin()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (SELECT 1 FROM public.angajati a WHERE a.id = public.app_uid()
        AND (lower(coalesce(a.tip, '')) IN ('owner', 'admin') OR lower(coalesce(a.nume, '')) IN ('alina', 'ionela')));
$$;

-- Lista de nume pentru ecranul de autentificare (doar id și nume)
CREATE OR REPLACE FUNCTION public.app_names()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nume', nume, 'activ', true) ORDER BY nume), '[]'::jsonb)
    FROM public.angajati WHERE activ;
$$;

-- Fișa celui conectat (fără PIN)
CREATE OR REPLACE FUNCTION public.app_me()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$ SELECT to_jsonb(a) - 'pin' FROM public.angajati a WHERE a.id = public.app_uid(); $$;

-- Autentificare: nume + PIN → cod de sesiune. După 8 PIN-uri greșite, pauză 10 minute pentru acel nume.
CREATE OR REPLACE FUNCTION public.app_login(p_user_id UUID, p_pin TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_a public.angajati%ROWTYPE;
    v_token TEXT;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('login:' || p_user_id::text));
    IF (SELECT count(*) FROM public.app_login_attempts WHERE angajat_id = p_user_id AND at > now() - interval '10 minutes') >= 8 THEN
        RETURN jsonb_build_object('ok', false, 'message', 'Prea multe încercări. Așteaptă 10 minute și încearcă din nou.');
    END IF;
    SELECT * INTO v_a FROM public.angajati WHERE id = p_user_id AND activ AND pin = p_pin;
    IF NOT FOUND THEN
        INSERT INTO public.app_login_attempts (angajat_id)
            SELECT id FROM public.angajati WHERE id = p_user_id;
        RETURN jsonb_build_object('ok', false, 'message', 'PIN incorect sau utilizator inexistent!');
    END IF;
    DELETE FROM public.app_login_attempts WHERE angajat_id = p_user_id OR at < now() - interval '1 day';
    DELETE FROM public.app_sessions WHERE expires_at < now();
    v_token := encode(sha256(convert_to(gen_random_uuid()::text || gen_random_uuid()::text || gen_random_uuid()::text, 'UTF8')), 'hex');
    INSERT INTO public.app_sessions (token_hash, angajat_id) VALUES (sha256(convert_to(v_token, 'UTF8')), v_a.id);
    RETURN jsonb_build_object('ok', true, 'token', v_token, 'user', to_jsonb(v_a) - 'pin');
END;
$$;

CREATE OR REPLACE FUNCTION public.app_logout()
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$ DELETE FROM public.app_sessions WHERE token_hash = public.app_token_hash(); $$;

-- Lista angajaților: adminul vede fișa întreagă fără PIN; restul văd doar numele și locația
CREATE OR REPLACE FUNCTION public.app_angajati()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
    SELECT coalesce(jsonb_agg(CASE WHEN public.app_is_admin() THEN to_jsonb(a) - 'pin'
        ELSE jsonb_build_object('id', a.id, 'nume', a.nume, 'tip', a.tip, 'activ', a.activ, 'locatie_implicita', a.locatie_implicita) END
        ORDER BY a.nume), '[]'::jsonb)
    FROM public.angajati a WHERE public.app_uid() IS NOT NULL;
$$;

-- Funcțiile de numerar acceptă și sesiunea, pe lângă PIN
CREATE OR REPLACE FUNCTION public.is_rewind_active_user(p_user_id UUID, p_pin TEXT)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (SELECT 1 FROM public.angajati a WHERE a.id = p_user_id AND a.activ
        AND (a.pin = p_pin OR a.id = public.app_uid()));
$$;
CREATE OR REPLACE FUNCTION public.is_rewind_admin(p_user_id UUID, p_pin TEXT)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (SELECT 1 FROM public.angajati a WHERE a.id = p_user_id AND a.activ
        AND (a.pin = p_pin OR a.id = public.app_uid())
        AND (lower(coalesce(a.tip, '')) IN ('owner', 'admin') OR lower(coalesce(a.nume, '')) IN ('alina', 'ionela')));
$$;

GRANT EXECUTE ON FUNCTION public.app_token_hash(), public.app_uid(), public.app_is_admin(), public.app_names(),
    public.app_me(), public.app_login(UUID, TEXT), public.app_logout(), public.app_angajati() TO anon, authenticated;


-- ============================================================================
-- PARTEA 3: COMENZI, RECEPȚIE DE MARFĂ, ÎNCASĂRI (v10)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.comenzi (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    canal TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'trimisa' CHECK (status IN ('trimisa', 'primita', 'anulata')),
    nota TEXT,
    creata_de UUID REFERENCES public.angajati(id),
    creata_de_nume TEXT,
    creata_la TIMESTAMPTZ NOT NULL DEFAULT now(),
    inchisa_la TIMESTAMPTZ,
    client_ref UUID UNIQUE
);
CREATE TABLE IF NOT EXISTS public.comenzi_linii (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    comanda_id UUID NOT NULL REFERENCES public.comenzi(id) ON DELETE CASCADE,
    produs_id UUID REFERENCES public.produse(id) ON DELETE SET NULL,
    produs_nume TEXT NOT NULL,
    unitate TEXT,
    locatie TEXT NOT NULL REFERENCES public.locations(id),
    cantitate NUMERIC(12,2) NOT NULL CHECK (cantitate > 0),
    primit NUMERIC(12,2)
);
CREATE INDEX IF NOT EXISTS idx_comenzi_linii_comanda ON public.comenzi_linii (comanda_id);
CREATE INDEX IF NOT EXISTS idx_comenzi_status ON public.comenzi (status, creata_la DESC);

-- O recepție = o livrare primită la o locație
CREATE TABLE IF NOT EXISTS public.receptii (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    locatie TEXT NOT NULL REFERENCES public.locations(id),
    comanda_id UUID REFERENCES public.comenzi(id) ON DELETE SET NULL,
    furnizor TEXT,
    valoare NUMERIC(12,2),
    platit TEXT NOT NULL DEFAULT 'neplatit' CHECK (platit IN ('seif', 'casa', 'neplatit')),
    poza_path TEXT,
    data DATE NOT NULL DEFAULT (now() AT TIME ZONE 'Europe/Bucharest')::date,
    primit_de UUID REFERENCES public.angajati(id),
    primit_de_nume TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    client_ref UUID UNIQUE
);
CREATE TABLE IF NOT EXISTS public.receptii_linii (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    receptie_id UUID NOT NULL REFERENCES public.receptii(id) ON DELETE CASCADE,
    produs_id UUID REFERENCES public.produse(id) ON DELETE CASCADE,
    locatie TEXT NOT NULL,
    cantitate NUMERIC(12,2) NOT NULL CHECK (cantitate > 0),
    data DATE NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_receptii_linii_data ON public.receptii_linii (data, locatie);

-- Vânzările zilei, de pe raportul Z
CREATE TABLE IF NOT EXISTS public.incasari_zilnice (
    locatie TEXT NOT NULL REFERENCES public.locations(id),
    data DATE NOT NULL,
    total NUMERIC(12,2) NOT NULL CHECK (total >= 0),
    numerar NUMERIC(12,2) CHECK (numerar >= 0),
    trecut_de UUID REFERENCES public.angajati(id),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (locatie, data)
);

-- Citirea: comenzile și recepțiile pentru echipă, încasările doar pentru admini. Scrierea: doar prin funcții.
DO $$
DECLARE t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY['comenzi', 'comenzi_linii', 'receptii', 'receptii_linii', 'incasari_zilnice'] LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', t);
        EXECUTE format('GRANT SELECT ON public.%I TO anon', t);
        EXECUTE format('DROP POLICY IF EXISTS app_citire ON public.%I', t);
        EXECUTE format('CREATE POLICY app_citire ON public.%I FOR SELECT TO anon USING ((SELECT %s))', t,
            CASE WHEN t = 'incasari_zilnice' THEN 'public.app_is_admin()' ELSE 'public.app_uid() IS NOT NULL' END);
    END LOOP;
END $$;

-- Stocul e ținut ca text în aplicație: "12", "12,5" sau gol
CREATE OR REPLACE FUNCTION public.stoc_numar(p TEXT)
RETURNS NUMERIC LANGUAGE sql IMMUTABLE
AS $$ SELECT CASE WHEN replace(trim(coalesce(p, '')), ',', '.') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN replace(trim(p), ',', '.')::numeric END; $$;

-- Trimite comanda către un furnizor (admin). "Necesar"-ul comandat se golește, ca seara viitoare să pornească de la zero.
CREATE OR REPLACE FUNCTION public.comanda_trimite(
    p_user_id UUID, p_pin TEXT, p_canal TEXT, p_linii JSONB, p_nota TEXT DEFAULT NULL, p_client_ref UUID DEFAULT NULL
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE v_id UUID; v_n INT;
BEGIN
    IF NOT public.is_rewind_admin(p_user_id, p_pin) THEN RAISE EXCEPTION 'Comenzile le trimite un administrator.'; END IF;
    IF COALESCE(trim(p_canal), '') = '' THEN RAISE EXCEPTION 'Alege furnizorul.'; END IF;
    IF p_client_ref IS NOT NULL THEN
        SELECT id INTO v_id FROM public.comenzi WHERE client_ref = p_client_ref;
        IF FOUND THEN RETURN jsonb_build_object('ok', true, 'id', v_id, 'duplicate', true); END IF;
    END IF;
    INSERT INTO public.comenzi (canal, nota, creata_de, creata_de_nume, client_ref)
    SELECT trim(p_canal), NULLIF(trim(p_nota), ''), a.id, a.nume, p_client_ref FROM public.angajati a WHERE a.id = p_user_id
    RETURNING id INTO v_id;
    INSERT INTO public.comenzi_linii (comanda_id, produs_id, produs_nume, unitate, locatie, cantitate)
    SELECT v_id, p.id, p.nume, p.unitate, l.locatie, SUM(ROUND(l.cantitate, 2))
    FROM jsonb_to_recordset(p_linii) AS l(produs_id UUID, locatie TEXT, cantitate NUMERIC)
    JOIN public.produse p ON p.id = l.produs_id
    WHERE l.cantitate > 0 GROUP BY p.id, p.nume, p.unitate, l.locatie;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n = 0 THEN RAISE EXCEPTION 'Comanda are nevoie de cel puțin un produs.'; END IF;
    UPDATE public.inventar i SET necesar = '' FROM public.comenzi_linii l
    WHERE l.comanda_id = v_id AND i.produs_id = l.produs_id AND i.locatie = l.locatie;
    RETURN jsonb_build_object('ok', true, 'id', v_id, 'linii', v_n);
END;
$$;

CREATE OR REPLACE FUNCTION public.comanda_anuleaza(p_user_id UUID, p_pin TEXT, p_comanda_id UUID)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_rewind_admin(p_user_id, p_pin) THEN RAISE EXCEPTION 'Doar un administrator poate închide comanda.'; END IF;
    UPDATE public.comenzi SET status = CASE WHEN EXISTS (SELECT 1 FROM public.receptii r WHERE r.comanda_id = p_comanda_id)
        THEN 'primita' ELSE 'anulata' END, inchisa_la = now()
    WHERE id = p_comanda_id AND status = 'trimisa';
    IF NOT FOUND THEN RAISE EXCEPTION 'Comanda este deja închisă.'; END IF;
    RETURN jsonb_build_object('ok', true);
END;
$$;

-- A venit marfa: crește stocul, leagă livrarea de comandă, pune factura în Facturi și plata în Numerar. Totul sau nimic.
CREATE OR REPLACE FUNCTION public.primeste_marfa(
    p_user_id UUID, p_pin TEXT, p_locatie TEXT, p_linii JSONB,
    p_comanda_id UUID DEFAULT NULL, p_furnizor TEXT DEFAULT NULL, p_valoare NUMERIC DEFAULT NULL,
    p_platit TEXT DEFAULT 'neplatit', p_poza_path TEXT DEFAULT NULL, p_client_ref UUID DEFAULT NULL
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
    v_id UUID; v_nume TEXT; v_n INT; v_status TEXT; v_furnizor TEXT := NULLIF(trim(p_furnizor), '');
    v_azi DATE := (now() AT TIME ZONE 'Europe/Bucharest')::date;
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN RAISE EXCEPTION 'Autentificare invalidă.'; END IF;
    PERFORM 1 FROM public.locations WHERE id = p_locatie AND active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Locație necunoscută: %', p_locatie; END IF;
    IF p_platit NOT IN ('seif', 'casa', 'neplatit') THEN RAISE EXCEPTION 'Alege cum s-a plătit.'; END IF;
    IF p_platit <> 'neplatit' AND COALESCE(p_valoare, 0) <= 0 THEN RAISE EXCEPTION 'Scrie suma plătită.'; END IF;

    PERFORM pg_advisory_xact_lock(hashtext('marfa:' || p_locatie));
    IF p_client_ref IS NOT NULL THEN
        SELECT id INTO v_id FROM public.receptii WHERE client_ref = p_client_ref;
        IF FOUND THEN RETURN jsonb_build_object('ok', true, 'id', v_id, 'duplicate', true); END IF;
    END IF;
    IF p_comanda_id IS NOT NULL THEN
        SELECT status, COALESCE(v_furnizor, canal) INTO v_status, v_furnizor FROM public.comenzi WHERE id = p_comanda_id FOR UPDATE;
        IF v_status IS DISTINCT FROM 'trimisa' THEN RAISE EXCEPTION 'Comanda este deja închisă.'; END IF;
        IF EXISTS (SELECT 1 FROM public.receptii WHERE comanda_id = p_comanda_id AND locatie = p_locatie) THEN
            RAISE EXCEPTION 'Marfa din această comandă este deja primită la locația ta.';
        END IF;
    END IF;

    SELECT nume INTO v_nume FROM public.angajati WHERE id = p_user_id;
    INSERT INTO public.receptii (locatie, comanda_id, furnizor, valoare, platit, poza_path, data, primit_de, primit_de_nume, client_ref)
    VALUES (p_locatie, p_comanda_id, v_furnizor, ROUND(p_valoare, 2), p_platit, NULLIF(p_poza_path, ''), v_azi, p_user_id, v_nume, p_client_ref)
    RETURNING id INTO v_id;

    INSERT INTO public.receptii_linii (receptie_id, produs_id, locatie, cantitate, data)
    SELECT v_id, p.id, p_locatie, SUM(ROUND(l.cantitate, 2)), v_azi
    FROM jsonb_to_recordset(p_linii) AS l(produs_id UUID, cantitate NUMERIC)
    JOIN public.produse p ON p.id = l.produs_id WHERE l.cantitate > 0 GROUP BY p.id;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n = 0 THEN RAISE EXCEPTION 'Scrie cantitatea la cel puțin un produs.'; END IF;

    INSERT INTO public.inventar AS i (produs_id, locatie, stoc, necesar, actualizat_la, actualizat_de)
    SELECT r.produs_id, p_locatie, trim_scale(r.cantitate)::text, '', now(), v_nume FROM public.receptii_linii r WHERE r.receptie_id = v_id
    ON CONFLICT (produs_id, locatie) DO UPDATE
    SET stoc = trim_scale(COALESCE(public.stoc_numar(i.stoc), 0) + public.stoc_numar(EXCLUDED.stoc))::text,
        actualizat_la = now(), actualizat_de = v_nume;

    IF p_comanda_id IS NOT NULL THEN
        UPDATE public.comenzi_linii l SET primit = COALESCE((SELECT r.cantitate FROM public.receptii_linii r
            WHERE r.receptie_id = v_id AND r.produs_id = l.produs_id), 0)
        WHERE l.comanda_id = p_comanda_id AND l.locatie = p_locatie;
        IF NOT EXISTS (SELECT 1 FROM public.comenzi_linii WHERE comanda_id = p_comanda_id AND primit IS NULL) THEN
            UPDATE public.comenzi SET status = 'primita', inchisa_la = now() WHERE id = p_comanda_id;
        END IF;
    END IF;

    IF p_platit <> 'neplatit' THEN
        PERFORM public.cash_pay(p_user_id, p_pin, p_locatie, p_platit, p_valoare, 'Marfă',
            CASE WHEN COALESCE(p_poza_path, '') = '' THEN v_furnizor END, NULLIF(p_poza_path, ''),
            CASE WHEN COALESCE(p_poza_path, '') <> '' THEN v_furnizor END, p_client_ref);
    ELSIF COALESCE(p_poza_path, '') <> '' AND v_furnizor IS NOT NULL THEN
        INSERT INTO public.facturi (furnizor, poza_url, adaugat_de, locatie, valoare)
        VALUES (v_furnizor, p_poza_path, v_nume, p_locatie, COALESCE(ROUND(p_valoare, 2), 0));
    END IF;
    RETURN jsonb_build_object('ok', true, 'id', v_id, 'produse', v_n);
END;
$$;

-- Închiderea zilei + totalul vânzărilor de pe Z (numerar + card), într-un singur pas
CREATE OR REPLACE FUNCTION public.inchide_ziua(
    p_user_id UUID, p_pin TEXT, p_location_id TEXT, p_z_total NUMERIC,
    p_z_cash NUMERIC, p_to_safe NUMERIC, p_left_in_till NUMERIC,
    p_safe_counted NUMERIC DEFAULT NULL, p_business_date DATE DEFAULT NULL,
    p_note TEXT DEFAULT NULL, p_preview BOOLEAN DEFAULT false
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE v JSONB;
BEGIN
    IF p_z_total IS NULL OR p_z_total < 0 THEN RAISE EXCEPTION 'Scrie totalul de pe raportul Z.'; END IF;
    IF p_z_total < COALESCE(p_z_cash, 0) THEN
        RAISE EXCEPTION 'Totalul Z include și numerarul, deci e cel puțin cât numerarul. Verifică cele două sume.';
    END IF;
    v := public.cash_close_day(p_user_id, p_pin, p_location_id, p_z_cash, p_to_safe, p_left_in_till,
        p_safe_counted, p_business_date, p_note, p_preview);
    IF NOT p_preview THEN
        INSERT INTO public.incasari_zilnice (locatie, data, total, numerar, trecut_de)
        VALUES (p_location_id, (v->>'closing_date')::date, ROUND(p_z_total, 2), ROUND(p_z_cash, 2), p_user_id)
        ON CONFLICT (locatie, data) DO UPDATE
        SET total = EXCLUDED.total, numerar = EXCLUDED.numerar, trecut_de = EXCLUDED.trecut_de, updated_at = now();
    END IF;
    RETURN v || jsonb_build_object('z_total', ROUND(p_z_total, 2));
END;
$$;

-- Adminul completează sau corectează vânzările unei zile
CREATE OR REPLACE FUNCTION public.incasare_seteaza(
    p_user_id UUID, p_pin TEXT, p_locatie TEXT, p_data DATE, p_total NUMERIC, p_numerar NUMERIC DEFAULT NULL
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
    IF NOT public.is_rewind_admin(p_user_id, p_pin) THEN RAISE EXCEPTION 'Doar un administrator poate corecta încasările.'; END IF;
    IF p_data IS NULL OR p_data > (now() AT TIME ZONE 'Europe/Bucharest')::date THEN RAISE EXCEPTION 'Alege o zi până azi inclusiv.'; END IF;
    IF p_total IS NULL OR p_total < COALESCE(p_numerar, 0) THEN RAISE EXCEPTION 'Verifică totalul.'; END IF;
    INSERT INTO public.incasari_zilnice (locatie, data, total, numerar, trecut_de)
    VALUES (p_locatie, p_data, ROUND(p_total, 2), ROUND(p_numerar, 2), p_user_id)
    ON CONFLICT (locatie, data) DO UPDATE
    SET total = EXCLUDED.total, numerar = COALESCE(EXCLUDED.numerar, incasari_zilnice.numerar), trecut_de = EXCLUDED.trecut_de, updated_at = now();
    RETURN jsonb_build_object('ok', true);
END;
$$;

GRANT EXECUTE ON FUNCTION public.comanda_trimite(UUID, TEXT, TEXT, JSONB, TEXT, UUID), public.comanda_anuleaza(UUID, TEXT, UUID),
    public.primeste_marfa(UUID, TEXT, TEXT, JSONB, UUID, TEXT, NUMERIC, TEXT, TEXT, UUID),
    public.inchide_ziua(UUID, TEXT, TEXT, NUMERIC, NUMERIC, NUMERIC, NUMERIC, NUMERIC, DATE, TEXT, BOOLEAN),
    public.incasare_seteaza(UUID, TEXT, TEXT, DATE, NUMERIC, NUMERIC) TO anon;

-- Fix RLS pe inventar_log: upsert-ul pe (produs_id, locatie, data) are nevoie de politică UPDATE
GRANT SELECT, INSERT, UPDATE ON public.inventar_log TO anon, authenticated;
DROP POLICY IF EXISTS "inventar_log_update_anon" ON public.inventar_log;
CREATE POLICY "inventar_log_update_anon"
    ON public.inventar_log
    FOR UPDATE
    TO anon, authenticated
    USING (true)
    WITH CHECK (true);

COMMIT;
NOTIFY pgrst, 'reload schema';
SELECT 'Baza de date este pregătită pentru v10.' AS rezultat;
