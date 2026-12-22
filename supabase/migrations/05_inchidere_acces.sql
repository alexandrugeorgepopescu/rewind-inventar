-- ============================================================================
-- 05: SECURITATE, PASUL 2 (închiderea accesului)
-- Se rulează DOAR după ce toate telefoanele au v10.
-- Politicile existente rămân; peste ele se adaugă condiția „conectat în aplicație".
-- Înapoi la starea de dinainte: 05_inapoi.sql
-- ============================================================================
BEGIN;

DO $$
DECLARE
    t TEXT;
    tabele TEXT[] := ARRAY['angajati','produse','canale','inventar','inventar_log','notite_tura','program_zile',
        'proceduri_checklists','proceduri_itemi','proceduri_bifari','retete','sesiuni_aprovizionare','sesiuni_linii',
        'facturi','push_abonamente','locations','cash_movements','perioade_salarizare','bonusuri','fluturasi'];
BEGIN
    IF to_regprocedure('public.app_uid()') IS NULL THEN
        RAISE EXCEPTION 'Rulează întâi 04_v10_tot_intr_un_fisier.sql.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.app_sessions) THEN
        RAISE EXCEPTION 'Nimeni nu s-a conectat încă din v10. Publică întâi aplicația și conectează-te o dată.';
    END IF;
    FOREACH t IN ARRAY tabele LOOP
        IF to_regclass('public.' || t) IS NULL THEN CONTINUE; END IF;
        -- tabel fără RLS: îl pornim și păstrăm exact accesul de până acum (drepturile din GRANT)
        IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || t)::regclass) THEN
            EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
            EXECUTE format('DROP POLICY IF EXISTS app_acces_existent ON public.%I', t);
            EXECUTE format('CREATE POLICY app_acces_existent ON public.%I FOR ALL TO PUBLIC USING (true) WITH CHECK (true)', t);
        END IF;
        EXECUTE format('DROP POLICY IF EXISTS app_doar_conectat ON public.%I', t);
        EXECUTE format('CREATE POLICY app_doar_conectat ON public.%I AS RESTRICTIVE FOR ALL TO PUBLIC '
            || 'USING ((SELECT public.app_uid()) IS NOT NULL) WITH CHECK ((SELECT public.app_uid()) IS NOT NULL)', t);
    END LOOP;
END $$;

-- Salarii: fiecare își vede doar fluturașii și bonusurile; adminul vede și modifică tot
DO $$
DECLARE t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY['bonusuri','fluturasi'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS app_salarii_citire ON public.%I', t);
        EXECUTE format('CREATE POLICY app_salarii_citire ON public.%I AS RESTRICTIVE FOR SELECT TO PUBLIC '
            || 'USING ((SELECT public.app_is_admin()) OR angajat_id = (SELECT public.app_uid()))', t);
    END LOOP;
    FOREACH t IN ARRAY ARRAY['bonusuri','fluturasi','perioade_salarizare'] LOOP
        EXECUTE format('DROP POLICY IF EXISTS app_salarii_ins ON public.%I', t);
        EXECUTE format('DROP POLICY IF EXISTS app_salarii_upd ON public.%I', t);
        EXECUTE format('DROP POLICY IF EXISTS app_salarii_del ON public.%I', t);
        EXECUTE format('CREATE POLICY app_salarii_ins ON public.%I AS RESTRICTIVE FOR INSERT TO PUBLIC WITH CHECK ((SELECT public.app_is_admin()))', t);
        EXECUTE format('CREATE POLICY app_salarii_upd ON public.%I AS RESTRICTIVE FOR UPDATE TO PUBLIC USING ((SELECT public.app_is_admin()))', t);
        EXECUTE format('CREATE POLICY app_salarii_del ON public.%I AS RESTRICTIVE FOR DELETE TO PUBLIC USING ((SELECT public.app_is_admin()))', t);
    END LOOP;
END $$;

-- Angajați: PIN-ul, tariful și salariul ies din citirea directă; aplicația le ia prin app_me / app_angajati
REVOKE ALL ON public.angajati FROM PUBLIC, anon, authenticated;
GRANT SELECT (id, nume) ON public.angajati TO anon, authenticated; -- numele de lângă ture

-- Sold: întoarce cifre doar când cererea vine de la cineva conectat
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
    IF public.app_uid() IS NULL AND NULLIF(current_setting('request.headers', true), '') IS NOT NULL THEN
        RAISE EXCEPTION 'Conectează-te în aplicație.';
    END IF;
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
ALTER VIEW public.v_cash_admin_summary SET (security_invoker = true);
GRANT SELECT ON public.locations, public.cash_movements TO anon; -- citirea trece prin politica „conectat"

-- Numerarul se scrie doar din sesiunea persoanei respective
CREATE OR REPLACE FUNCTION public.is_rewind_active_user(p_user_id UUID, p_pin TEXT)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$ SELECT p_user_id IS NOT NULL AND p_user_id = public.app_uid(); $$;
CREATE OR REPLACE FUNCTION public.is_rewind_admin(p_user_id UUID, p_pin TEXT)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $$
    SELECT EXISTS (SELECT 1 FROM public.angajati a WHERE a.id = p_user_id AND a.activ
        AND public.app_uid() IS NOT NULL
        AND (a.id = public.app_uid() OR a.pin = p_pin)
        AND (lower(coalesce(a.tip, '')) IN ('owner', 'admin') OR lower(coalesce(a.nume, '')) IN ('alina', 'ionela')));
$$;
REVOKE EXECUTE ON FUNCTION public.is_rewind_active_user(UUID, TEXT), public.is_rewind_admin(UUID, TEXT) FROM PUBLIC, anon, authenticated;

COMMIT;
NOTIFY pgrst, 'reload schema';
SELECT 'Accesul este închis. Datele se văd doar după conectare.' AS rezultat;
