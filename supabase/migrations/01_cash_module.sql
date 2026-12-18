-- ============================================================================
-- MIGRATION 01: MODUL NUMERAR (SEIF + CASĂ) PE LOCAȚIE — IDEMPOTENT
-- Proiect: Rewind Inventar (btucmapzyzpnzdswisvq)
-- ============================================================================

-- 1. Tabel mic `locations` (cele 4 locații + ore închidere + praguri alerte numerar)
CREATE TABLE IF NOT EXISTS public.locations (
    id TEXT PRIMARY KEY,
    label TEXT NOT NULL,
    short_label TEXT NOT NULL,
    close_hour_mon_sat TIME NOT NULL DEFAULT '16:30:00',
    close_hour_sun TIME NOT NULL DEFAULT '17:00:00',
    cash_diff_threshold NUMERIC(12,2) NOT NULL DEFAULT 20.00,
    safe_pickup_threshold NUMERIC(12,2) NOT NULL DEFAULT 1000.00,
    active BOOLEAN NOT NULL DEFAULT true,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO public.locations (id, label, short_label, close_hour_mon_sat, close_hour_sun, cash_diff_threshold, safe_pickup_threshold)
VALUES
    ('Pacurari',  'Kaufland Păcurari',  'PĂCURARI',     '16:30:00', '17:00:00', 20.00, 1000.00),
    ('Miroslava', 'Miroslava',          'MIROSLAVA',    '19:30:00', '19:30:00', 20.00, 1000.00),
    ('Alexandru', 'Kaufland Alexandru', 'K. ALEXANDRU', '16:30:00', '17:00:00', 20.00, 1000.00),
    ('Tudor',     'Kaufland Tudor',     'K. TUDOR',     '16:30:00', '17:00:00', 20.00, 1000.00)
ON CONFLICT (id) DO UPDATE SET
    label = EXCLUDED.label,
    short_label = EXCLUDED.short_label;

ALTER TABLE public.locations ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "locations_select_anon" ON public.locations;
CREATE POLICY "locations_select_anon"
    ON public.locations FOR SELECT TO anon
    USING (true);

-- 2. Tabel principal `cash_movements` (registru unic, strict append-only)
CREATE TABLE IF NOT EXISTS public.cash_movements (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    location_id TEXT NOT NULL REFERENCES public.locations(id),
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    created_by UUID NOT NULL REFERENCES public.angajati(id),
    pocket TEXT NOT NULL CHECK (pocket IN ('seif', 'casa')),
    type TEXT NOT NULL CHECK (type IN (
        'numarare',
        'incasare_numerar',
        'mutare_casa_seif',
        'plata_din_casa',
        'ridicare_seif',
        'fond_casa',
        'corectie'
    )),
    amount NUMERIC(12,2) NOT NULL CHECK (amount >= 0),
    signed_amount NUMERIC(12,2) NOT NULL,
    diff NUMERIC(12,2),
    category TEXT,
    note TEXT,
    photo_path TEXT,
    related_id UUID,
    confirmed_by UUID REFERENCES public.angajati(id),
    confirmed_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_cash_movements_loc_pocket_time
    ON public.cash_movements (location_id, pocket, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cash_movements_created_at
    ON public.cash_movements (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cash_movements_related_id
    ON public.cash_movements (related_id)
    WHERE related_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_cash_movements_unconfirmed_pickups
    ON public.cash_movements (location_id, created_at DESC)
    WHERE type = 'ridicare_seif' AND confirmed_at IS NULL;

-- 3. RLS STRICT APPEND-ONLY pe `cash_movements`
-- Staff/anon poate doar SELECT și INSERT (doar tipurile non-admin).
-- FĂRĂ politici UPDATE sau DELETE => orice editare sau ștergere de la client este REFUTATĂ de PostgreSQL!
ALTER TABLE public.cash_movements ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "cash_movements_select_anon" ON public.cash_movements;
CREATE POLICY "cash_movements_select_anon"
    ON public.cash_movements FOR SELECT TO anon
    USING (true);

DROP POLICY IF EXISTS "cash_movements_insert_staff_anon" ON public.cash_movements;
CREATE POLICY "cash_movements_insert_staff_anon"
    ON public.cash_movements FOR INSERT TO anon
    WITH CHECK (
        type IN ('numarare', 'incasare_numerar', 'mutare_casa_seif', 'plata_din_casa', 'fond_casa')
    );

DROP POLICY IF EXISTS "cash_movements_no_update" ON public.cash_movements;
DROP POLICY IF EXISTS "cash_movements_no_delete" ON public.cash_movements;

-- 4. Funcții helper pentru verificare PIN & roluri (refolosesc `angajati`)
CREATE OR REPLACE FUNCTION public.is_rewind_active_user(p_user_id UUID, p_pin TEXT)
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.angajati a
        WHERE a.id = p_user_id
          AND a.pin = p_pin
          AND a.activ = true
    );
$$;

CREATE OR REPLACE FUNCTION public.is_rewind_admin(p_user_id UUID, p_pin TEXT)
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.angajati a
        WHERE a.id = p_user_id
          AND a.pin = p_pin
          AND a.activ = true
          AND (
              lower(coalesce(a.tip, '')) IN ('owner', 'admin')
              OR lower(coalesce(a.nume, '')) IN ('alina', 'ionela')
          )
    );
$$;

-- 5. Funcția `cash_balance(p_location, p_pocket)`:
-- Sold teoretic = ultima 'numarare' + toate mișcările de după ea (created_at > ultima numarare)
CREATE OR REPLACE FUNCTION public.cash_balance(p_location TEXT, p_pocket TEXT)
RETURNS TABLE (
    location_id TEXT,
    pocket TEXT,
    theoretical_balance NUMERIC(12,2),
    last_count_amount NUMERIC(12,2),
    last_count_at TIMESTAMPTZ,
    last_count_by UUID,
    last_count_by_name TEXT,
    last_count_diff NUMERIC(12,2)
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_last_id UUID;
    v_last_amount NUMERIC(12,2) := 0;
    v_last_at TIMESTAMPTZ := NULL;
    v_last_by UUID := NULL;
    v_last_by_name TEXT := NULL;
    v_last_diff NUMERIC(12,2) := NULL;
    v_delta NUMERIC(12,2) := 0;
BEGIN
    SELECT cm.id, cm.amount, cm.created_at, cm.created_by, a.nume, cm.diff
    INTO v_last_id, v_last_amount, v_last_at, v_last_by, v_last_by_name, v_last_diff
    FROM public.cash_movements cm
    LEFT JOIN public.angajati a ON a.id = cm.created_by
    WHERE cm.location_id = p_location
      AND cm.pocket = p_pocket
      AND cm.type = 'numarare'
    ORDER BY cm.created_at DESC, cm.id DESC
    LIMIT 1;

    IF v_last_at IS NULL THEN
        v_last_amount := 0;
        SELECT COALESCE(SUM(cm.signed_amount), 0)
        INTO v_delta
        FROM public.cash_movements cm
        WHERE cm.location_id = p_location
          AND cm.pocket = p_pocket
          AND cm.type <> 'numarare';
    ELSE
        SELECT COALESCE(SUM(cm.signed_amount), 0)
        INTO v_delta
        FROM public.cash_movements cm
        WHERE cm.location_id = p_location
          AND cm.pocket = p_pocket
          AND cm.type <> 'numarare'
          AND cm.created_at > v_last_at;
    END IF;

    RETURN QUERY SELECT
        p_location,
        p_pocket,
        ROUND(COALESCE(v_last_amount, 0) + COALESCE(v_delta, 0), 2),
        CASE WHEN v_last_at IS NOT NULL THEN v_last_amount ELSE NULL END,
        v_last_at,
        v_last_by,
        v_last_by_name,
        v_last_diff;
END;
$$;

-- 6. View sumar LIVE pe toate locațiile (pentru Admin / Puls)
CREATE OR REPLACE VIEW public.v_cash_admin_summary AS
WITH today_bounds AS (
    SELECT (date_trunc('day', now() AT TIME ZONE 'Europe/Bucharest') AT TIME ZONE 'Europe/Bucharest') AS start_today
)
SELECT
    l.id AS location_id,
    l.label,
    l.short_label,
    l.close_hour_mon_sat,
    l.close_hour_sun,
    l.cash_diff_threshold,
    l.safe_pickup_threshold,
    sb.theoretical_balance AS seif_balance,
    sb.last_count_amount AS seif_last_count,
    sb.last_count_at AS seif_last_count_at,
    sb.last_count_by_name AS seif_last_count_by,
    sb.last_count_diff AS seif_last_diff,
    cb.theoretical_balance AS casa_balance,
    cb.last_count_amount AS casa_last_count,
    cb.last_count_at AS casa_last_count_at,
    cb.last_count_by_name AS casa_last_count_by,
    cb.last_count_diff AS casa_last_diff,
    ROUND(COALESCE(sb.theoretical_balance, 0) + COALESCE(cb.theoretical_balance, 0), 2) AS total_balance,
    COALESCE((
        SELECT SUM(cm.amount)
        FROM public.cash_movements cm, today_bounds tb
        WHERE cm.location_id = l.id
          AND cm.type = 'incasare_numerar'
          AND cm.created_at >= tb.start_today
    ), 0)::NUMERIC(12,2) AS incasat_azi,
    COALESCE((
        SELECT SUM(cm.amount)
        FROM public.cash_movements cm, today_bounds tb
        WHERE cm.location_id = l.id
          AND cm.type IN ('plata_din_casa', 'ridicare_seif')
          AND cm.created_at >= tb.start_today
    ), 0)::NUMERIC(12,2) AS iesiri_azi,
    COALESCE((
        SELECT COUNT(*)
        FROM public.cash_movements cm
        WHERE cm.location_id = l.id
          AND cm.type = 'ridicare_seif'
          AND cm.confirmed_at IS NULL
    ), 0)::INT AS unconfirmed_pickups,
    (
        COALESCE(sb.last_count_at >= (SELECT start_today FROM today_bounds), false)
        OR COALESCE(cb.last_count_at >= (SELECT start_today FROM today_bounds), false)
    ) AS counted_today
FROM public.locations l
CROSS JOIN LATERAL public.cash_balance(l.id, 'seif') sb
CROSS JOIN LATERAL public.cash_balance(l.id, 'casa') cb
WHERE l.active = true;

GRANT SELECT ON public.v_cash_admin_summary TO anon;

-- 7. RPC `record_cash_movement` (SECURITY DEFINER — validare PIN, rol, diff, mutări pereche)
CREATE OR REPLACE FUNCTION public.record_cash_movement(
    p_user_id UUID,
    p_pin TEXT,
    p_location_id TEXT,
    p_pocket TEXT,
    p_type TEXT,
    p_amount NUMERIC,
    p_category TEXT DEFAULT NULL,
    p_note TEXT DEFAULT NULL,
    p_photo_path TEXT DEFAULT NULL,
    p_sign INTEGER DEFAULT 1
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_is_admin BOOLEAN;
    v_loc RECORD;
    v_bal RECORD;
    v_diff NUMERIC(12,2) := NULL;
    v_related UUID := NULL;
    v_id1 UUID;
    v_id2 UUID;
    v_signed NUMERIC(12,2);
    v_new_seif NUMERIC(12,2);
    v_new_casa NUMERIC(12,2);
    v_diff_alert BOOLEAN := false;
    v_pickup_alert BOOLEAN := false;
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Autentificare invalidă (utilizator inactiv sau PIN incorect).';
    END IF;

    v_is_admin := public.is_rewind_admin(p_user_id, p_pin);

    SELECT * INTO v_loc FROM public.locations WHERE id = p_location_id AND active = true;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Locație necunoscută: %', p_location_id;
    END IF;

    IF p_amount IS NULL OR p_amount < 0 THEN
        RAISE EXCEPTION 'Suma trebuie să fie pozitivă (>= 0).';
    END IF;

    IF p_type <> 'numarare' AND p_amount = 0 THEN
        RAISE EXCEPTION 'Suma trebuie să fie mai mare ca 0.';
    END IF;

    -- Restricții de rol (admin-only)
    IF p_type IN ('ridicare_seif', 'corectie') AND NOT v_is_admin THEN
        RAISE EXCEPTION 'Doar administratorii pot efectua operațiunea %.', p_type;
    END IF;

    -- Câmpuri obligatorii
    IF p_type = 'plata_din_casa' AND COALESCE(trim(p_category), '') = '' THEN
        RAISE EXCEPTION 'Categoria cheltuielii este obligatorie la plata din casă.';
    END IF;

    IF p_type = 'ridicare_seif' AND COALESCE(trim(p_category), '') = '' THEN
        RAISE EXCEPTION 'Scopul ridicării din seif este obligatoriu.';
    END IF;

    IF p_type = 'corectie' AND COALESCE(trim(p_note), '') = '' THEN
        RAISE EXCEPTION 'Motivul corecției este obligatoriu.';
    END IF;

    -- Executăm inserarea în funcție de tip
    IF p_type = 'numarare' THEN
        IF p_pocket NOT IN ('seif', 'casa') THEN
            RAISE EXCEPTION 'Pocket invalid: %', p_pocket;
        END IF;

        SELECT * INTO v_bal FROM public.cash_balance(p_location_id, p_pocket);
        -- Dacă a existat deja o numărare sau mișcări anterioare, calculăm diferența față de soldul teoretic
        IF v_bal.last_count_at IS NOT NULL OR v_bal.theoretical_balance <> 0 THEN
            v_diff := ROUND(p_amount - v_bal.theoretical_balance, 2);
        ELSE
            v_diff := 0;
        END IF;

        INSERT INTO public.cash_movements (
            location_id, created_by, pocket, type, amount, signed_amount, diff, note, photo_path
        ) VALUES (
            p_location_id, p_user_id, p_pocket, 'numarare', ROUND(p_amount, 2), 0, v_diff, NULLIF(trim(p_note), ''), p_photo_path
        ) RETURNING id INTO v_id1;

        IF ABS(COALESCE(v_diff, 0)) > v_loc.cash_diff_threshold THEN
            v_diff_alert := true;
        END IF;

    ELSIF p_type = 'mutare_casa_seif' THEN
        v_related := gen_random_uuid();

        INSERT INTO public.cash_movements (
            location_id, created_by, pocket, type, amount, signed_amount, note, related_id
        ) VALUES (
            p_location_id, p_user_id, 'casa', 'mutare_casa_seif', ROUND(p_amount, 2), -ROUND(p_amount, 2),
            COALESCE(NULLIF(trim(p_note), ''), 'Mutare casă → seif'), v_related
        ) RETURNING id INTO v_id1;

        INSERT INTO public.cash_movements (
            location_id, created_by, pocket, type, amount, signed_amount, note, related_id
        ) VALUES (
            p_location_id, p_user_id, 'seif', 'mutare_casa_seif', ROUND(p_amount, 2), ROUND(p_amount, 2),
            COALESCE(NULLIF(trim(p_note), ''), 'Mutare casă → seif'), v_related
        ) RETURNING id INTO v_id2;

    ELSIF p_type = 'incasare_numerar' THEN
        INSERT INTO public.cash_movements (
            location_id, created_by, pocket, type, amount, signed_amount, note, photo_path
        ) VALUES (
            p_location_id, p_user_id, 'casa', 'incasare_numerar', ROUND(p_amount, 2), ROUND(p_amount, 2),
            COALESCE(NULLIF(trim(p_note), ''), 'Încasare numerar raport X/Z'), p_photo_path
        ) RETURNING id INTO v_id1;

    ELSIF p_type = 'plata_din_casa' THEN
        INSERT INTO public.cash_movements (
            location_id, created_by, pocket, type, amount, signed_amount, category, note, photo_path
        ) VALUES (
            p_location_id, p_user_id, 'casa', 'plata_din_casa', ROUND(p_amount, 2), -ROUND(p_amount, 2),
            trim(p_category), NULLIF(trim(p_note), ''), p_photo_path
        ) RETURNING id INTO v_id1;

    ELSIF p_type = 'ridicare_seif' THEN
        INSERT INTO public.cash_movements (
            location_id, created_by, pocket, type, amount, signed_amount, category, note
        ) VALUES (
            p_location_id, p_user_id, 'seif', 'ridicare_seif', ROUND(p_amount, 2), -ROUND(p_amount, 2),
            trim(p_category), NULLIF(trim(p_note), '')
        ) RETURNING id INTO v_id1;

    ELSIF p_type = 'fond_casa' THEN
        INSERT INTO public.cash_movements (
            location_id, created_by, pocket, type, amount, signed_amount, note
        ) VALUES (
            p_location_id, p_user_id, 'casa', 'fond_casa', ROUND(p_amount, 2), ROUND(p_amount, 2),
            COALESCE(NULLIF(trim(p_note), ''), 'Fond de rest casă')
        ) RETURNING id INTO v_id1;

    ELSIF p_type = 'corectie' THEN
        IF p_pocket NOT IN ('seif', 'casa') THEN
            RAISE EXCEPTION 'Pocket invalid: %', p_pocket;
        END IF;
        v_signed := CASE WHEN COALESCE(p_sign, 1) < 0 THEN -ROUND(p_amount, 2) ELSE ROUND(p_amount, 2) END;
        INSERT INTO public.cash_movements (
            location_id, created_by, pocket, type, amount, signed_amount, note
        ) VALUES (
            p_location_id, p_user_id, p_pocket, 'corectie', ROUND(p_amount, 2), v_signed, trim(p_note)
        ) RETURNING id INTO v_id1;

    ELSE
        RAISE EXCEPTION 'Tip mișcare necunoscut: %', p_type;
    END IF;

    -- Recalculăm soldurile noi
    SELECT theoretical_balance INTO v_new_seif FROM public.cash_balance(p_location_id, 'seif');
    SELECT theoretical_balance INTO v_new_casa FROM public.cash_balance(p_location_id, 'casa');

    IF v_new_seif >= v_loc.safe_pickup_threshold THEN
        v_pickup_alert := true;
    END IF;

    RETURN jsonb_build_object(
        'id', v_id1,
        'paired_id', v_id2,
        'related_id', v_related,
        'location_id', p_location_id,
        'type', p_type,
        'amount', ROUND(p_amount, 2),
        'diff', v_diff,
        'seif_balance', v_new_seif,
        'casa_balance', v_new_casa,
        'diff_alert', v_diff_alert,
        'pickup_alert', v_pickup_alert,
        'diff_threshold', v_loc.cash_diff_threshold,
        'pickup_threshold', v_loc.safe_pickup_threshold
    );
END;
$$;

GRANT EXECUTE ON FUNCTION public.record_cash_movement(UUID, TEXT, TEXT, TEXT, TEXT, NUMERIC, TEXT, TEXT, TEXT, INTEGER) TO anon;

-- 8. RPC `confirm_cash_pickup`: barista confirmă ridicarea din seif (fără a deschide UPDATE direct!)
CREATE OR REPLACE FUNCTION public.confirm_cash_pickup(
    p_user_id UUID,
    p_pin TEXT,
    p_movement_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row RECORD;
BEGIN
    IF NOT public.is_rewind_active_user(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Autentificare invalidă.';
    END IF;

    SELECT * INTO v_row FROM public.cash_movements WHERE id = p_movement_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Mișcarea nu există.';
    END IF;

    IF v_row.type <> 'ridicare_seif' THEN
        RAISE EXCEPTION 'Doar ridicările din seif pot fi confirmate.';
    END IF;

    IF v_row.confirmed_at IS NOT NULL THEN
        RETURN jsonb_build_object('ok', true, 'already_confirmed', true, 'confirmed_at', v_row.confirmed_at);
    END IF;

    UPDATE public.cash_movements
    SET confirmed_by = p_user_id,
        confirmed_at = now()
    WHERE id = p_movement_id;

    RETURN jsonb_build_object('ok', true, 'confirmed_by', p_user_id, 'confirmed_at', now());
END;
$$;

GRANT EXECUTE ON FUNCTION public.confirm_cash_pickup(UUID, TEXT, UUID) TO anon;

-- 9. RPC `update_location_cash_thresholds`: admin poate edita pragul de diferență și pragul de ridicare seif
CREATE OR REPLACE FUNCTION public.update_location_cash_thresholds(
    p_user_id UUID,
    p_pin TEXT,
    p_location_id TEXT,
    p_diff_threshold NUMERIC,
    p_pickup_threshold NUMERIC
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_rewind_admin(p_user_id, p_pin) THEN
        RAISE EXCEPTION 'Doar administratorii pot modifica pragurile de numerar.';
    END IF;

    UPDATE public.locations
    SET cash_diff_threshold = GREATEST(0, COALESCE(p_diff_threshold, 20)),
        safe_pickup_threshold = GREATEST(0, COALESCE(p_pickup_threshold, 1000)),
        updated_at = now()
    WHERE id = p_location_id;

    RETURN jsonb_build_object('ok', true, 'location_id', p_location_id);
END;
$$;

GRANT EXECUTE ON FUNCTION public.update_location_cash_thresholds(UUID, TEXT, TEXT, NUMERIC, NUMERIC) TO anon;
GRANT EXECUTE ON FUNCTION public.cash_balance(TEXT, TEXT) TO anon;

-- 10. Extindere `push_abonamente` pentru țintire rol/angajat/locație (idempotent)
ALTER TABLE public.push_abonamente
    ADD COLUMN IF NOT EXISTS angajat_id UUID REFERENCES public.angajati(id),
    ADD COLUMN IF NOT EXISTS rol TEXT DEFAULT 'admin',
    ADD COLUMN IF NOT EXISTS locatie TEXT;

-- 11. Activare Supabase Realtime pe `cash_movements` (idempotent)
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = 'cash_movements'
    ) THEN
        ALTER PUBLICATION supabase_realtime ADD TABLE public.cash_movements;
    END IF;
END $$;
