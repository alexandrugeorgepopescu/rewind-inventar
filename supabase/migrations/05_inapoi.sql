-- ÎNAPOI la starea de dinainte de 05 (doar dacă apare o problemă). Datele rămân neatinse.
BEGIN;
DO $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT tablename, policyname FROM pg_policies WHERE schemaname = 'public'
             AND policyname IN ('app_doar_conectat','app_salarii_citire','app_salarii_ins','app_salarii_upd','app_salarii_del') LOOP
        EXECUTE format('DROP POLICY %I ON public.%I', r.policyname, r.tablename);
    END LOOP;
END $$;
GRANT SELECT ON public.angajati TO anon, authenticated;
ALTER VIEW public.v_cash_admin_summary SET (security_invoker = false);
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
COMMIT;
NOTIFY pgrst, 'reload schema';
SELECT 'Accesul de dinainte este restabilit.' AS rezultat;
