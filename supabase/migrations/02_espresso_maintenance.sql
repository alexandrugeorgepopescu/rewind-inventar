-- ============================================================================
-- MIGRATION 02: MODUL ÎNTREȚINERE ESPRESSOR + PRAG MINIM PE LOCAȚIE — IDEMPOTENT
-- Proiect: Rewind Inventar (btucmapzyzpnzdswisvq)
-- ============================================================================

-- 1. Coloană `prag_minim_locatii` (JSONB per locație, cu fallback pe `prag_minim`)
ALTER TABLE public.produse
    ADD COLUMN IF NOT EXISTS prag_minim_locatii JSONB NOT NULL DEFAULT '{}'::jsonb;

-- 2. Adăugare produs unic „Pudră curățare espressor” în categoria „Întreținere espressor”
-- UM: buc (= borcan), prag_minim_locatii = 1 borcan pe fiecare din cele 4 locații
INSERT INTO public.produse (
    id,
    nume,
    categorie,
    canal,
    unitate,
    locatii,
    ordine,
    activ,
    prag_minim,
    prag_galben,
    prag_minim_locatii
)
SELECT
    'e5000000-0000-0000-0000-000000000001'::uuid,
    'Pudră curățare espressor',
    'Întreținere espressor',
    'Online',
    'buc',
    ARRAY['Miroslava', 'Pacurari', 'Alexandru', 'Tudor'],
    10,
    true,
    1,
    2,
    '{"Miroslava": 1, "Pacurari": 1, "Alexandru": 1, "Tudor": 1}'::jsonb
WHERE NOT EXISTS (
    SELECT 1 FROM public.produse WHERE lower(nume) = lower('Pudră curățare espressor')
);

-- Dacă produsul există deja, ne asigurăm că are categoria, locațiile și prag_minim_locatii setate corect
UPDATE public.produse
SET categorie = 'Întreținere espressor',
    unitate = 'buc',
    locatii = ARRAY['Miroslava', 'Pacurari', 'Alexandru', 'Tudor'],
    activ = true,
    prag_minim = COALESCE(prag_minim, 1),
    prag_galben = COALESCE(prag_galben, 2),
    prag_minim_locatii = CASE
        WHEN prag_minim_locatii IS NULL OR prag_minim_locatii = '{}'::jsonb
        THEN '{"Miroslava": 1, "Pacurari": 1, "Alexandru": 1, "Tudor": 1}'::jsonb
        ELSE prag_minim_locatii
    END
WHERE lower(nume) = lower('Pudră curățare espressor');

-- 3. Adăugare pas „Backflush cu pudră” în checklist-ul ÎNCHIDERE (tab Ghid)
-- Bifele se salvează deja pe zi + locație în `proceduri_bifari`
INSERT INTO public.proceduri_itemi (
    id,
    checklist_id,
    text,
    ordine,
    activ
)
SELECT
    '11000000-0000-0000-0000-000000000413'::uuid,
    'c1000000-0000-0000-0000-000000000004'::uuid,
    'Backflush cu pudră (curățare grupuri espressor cu detergent backflush)',
    7,
    true
WHERE NOT EXISTS (
    SELECT 1
    FROM public.proceduri_itemi
    WHERE checklist_id = 'c1000000-0000-0000-0000-000000000004'::uuid
      AND lower(text) LIKE '%backflush%'
);
