-- ============================================================================
-- SCRIPT CURĂȚARE DATE [TEST] DIN `cash_movements`
-- Rulează în Supabase SQL Editor după validarea testelor de acceptanță,
-- astfel încât registrul real să pornească curat de la prima numărare a baristelor.
-- ============================================================================

DELETE FROM public.cash_movements
WHERE note LIKE '%[TEST]%'
   OR category LIKE '%[TEST]%';

-- Verificare: trebuie să returneze 0 rânduri rămase din test
SELECT COUNT(*) AS remaining_test_rows
FROM public.cash_movements
WHERE note LIKE '%[TEST]%'
   OR category LIKE '%[TEST]%';
