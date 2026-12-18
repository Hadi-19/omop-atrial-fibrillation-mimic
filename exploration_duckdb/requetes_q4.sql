-- =====================================================================
-- Étape 4 - Utilisabilité de l'entrepôt : requêtes sur concepts standard
-- vs requêtes sur codes sources.  À lancer sur mimic_omop.duckdb.
-- =====================================================================

-- ---------------------------------------------------------------------
-- R1. Cohorte FA
-- ---------------------------------------------------------------------
-- R1a. Concepts standard : 313217 (Atrial fibrillation) et tous ses descendants
SELECT count(DISTINCT co.person_id) AS patients_FA_standard
FROM condition_occurrence co
JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
WHERE ca.ancestor_concept_id = 313217;

-- R1b. Codes sources, requête « naïve » : catégories CIM I48 et 427.3
SELECT count(DISTINCT person_id) AS patients_FA_source_naif
FROM condition_occurrence
WHERE condition_source_value LIKE 'I48%' OR condition_source_value LIKE '4273%';

-- R1c. Le patient qui fait la différence (flutter seul)
SELECT person_id, condition_source_value, condition_concept_id, c.concept_name
FROM condition_occurrence co
LEFT JOIN concept c ON c.concept_id = co.condition_concept_id
WHERE (condition_source_value LIKE 'I48%' OR condition_source_value LIKE '4273%')
  AND person_id NOT IN (
      SELECT co2.person_id FROM condition_occurrence co2
      JOIN concept_ancestor ca ON ca.descendant_concept_id = co2.condition_concept_id
      WHERE ca.ancestor_concept_id = 313217);

-- R1d. Détail de la cohorte standard par concept (fusion CIM-9 / CIM-10)
SELECT c.concept_name, co.condition_concept_id,
       string_agg(DISTINCT co.condition_source_value, ', ') AS codes_sources,
       count(DISTINCT co.person_id) AS patients
FROM condition_occurrence co
JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
JOIN concept c ON c.concept_id = co.condition_concept_id
WHERE ca.ancestor_concept_id = 313217
GROUP BY ALL ORDER BY patients DESC;

-- ---------------------------------------------------------------------
-- R2. Anticoagulation orale des patients en FA
-- ---------------------------------------------------------------------
-- R2a. Concepts standard (ingrédients RxNorm)
WITH fa AS (
    SELECT DISTINCT co.person_id FROM condition_occurrence co
    JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
    WHERE ca.ancestor_concept_id = 313217)
SELECT c.concept_name AS ingredient, count(DISTINCT de.person_id) AS patients_FA
FROM drug_exposure de
JOIN fa USING (person_id)
JOIN concept c ON c.concept_id = de.drug_concept_id
WHERE de.drug_concept_id IN (1310149, 43013024, 40241331, 40228152)  -- warfarine, apixaban, rivaroxaban, dabigatran etexilate
GROUP BY ALL ORDER BY patients_FA DESC;

-- R2b. Codes sources (libellés MIMIC)
WITH fa AS (
    SELECT DISTINCT person_id FROM condition_occurrence
    WHERE condition_source_value IN ('42731','I480','I481','I482','I4891'))
SELECT de.drug_source_value, count(DISTINCT de.person_id) AS patients_FA
FROM drug_exposure de
JOIN fa USING (person_id)
WHERE regexp_matches(lower(de.drug_source_value), 'warfarin|apixaban|rivaroxaban|dabigatran')
GROUP BY ALL ORDER BY patients_FA DESC;

-- R2c. Proportion de patients FA sous anticoagulant oral (standard)
WITH fa AS (
    SELECT DISTINCT co.person_id FROM condition_occurrence co
    JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
    WHERE ca.ancestor_concept_id = 313217),
aco AS (
    SELECT DISTINCT person_id FROM drug_exposure
    WHERE drug_concept_id IN (1310149, 43013024, 40241331, 40228152))
SELECT count(*) AS patients_FA,
       count(aco.person_id) AS sous_anticoagulant_oral,
       round(100.0 * count(aco.person_id) / count(*), 1) AS pourcentage
FROM fa LEFT JOIN aco USING (person_id);

-- ---------------------------------------------------------------------
-- R3. INR des patients sous warfarine
-- ---------------------------------------------------------------------
-- R3a. Concept standard LOINC 6301-6 (concept_id 3022217)
SELECT count(*) AS mesures_INR, count(DISTINCT m.person_id) AS patients,
       round(median(m.value_as_number), 2) AS INR_median,
       round(100.0 * avg((m.value_as_number BETWEEN 2 AND 3)::INT), 1) AS pct_dans_cible_2_3
FROM measurement m
WHERE m.measurement_concept_id = 3022217
  AND m.person_id IN (SELECT person_id FROM drug_exposure WHERE drug_concept_id = 1310149);

-- R3b. Code source MIMIC (itemid 51237)
SELECT count(*) AS mesures_INR, count(DISTINCT person_id) AS patients
FROM measurement
WHERE measurement_source_value = '51237'
  AND person_id IN (SELECT person_id FROM drug_exposure WHERE drug_source_value = 'Warfarin');

-- ---------------------------------------------------------------------
-- R4. Limite : couverture de la standardisation (concept 0 = non aligné)
-- ---------------------------------------------------------------------
SELECT 'condition_occurrence' AS table_omop, count(*) AS lignes,
       round(100.0 * avg((condition_concept_id <> 0)::INT), 1) AS pct_standardise FROM condition_occurrence
UNION ALL
SELECT 'measurement', count(*), round(100.0 * avg((measurement_concept_id <> 0)::INT), 1) FROM measurement
UNION ALL
SELECT 'drug_exposure', count(*), round(100.0 * avg((drug_concept_id <> 0)::INT), 1) FROM drug_exposure;

-- R5. Contrôle qualité : événements hors période d'observation
SELECT 'measurement' AS table_omop, count(*) AS hors_periode
FROM measurement m JOIN observation_period o USING (person_id)
WHERE m.measurement_date NOT BETWEEN o.observation_period_start_date AND o.observation_period_end_date
UNION ALL
SELECT 'drug_exposure', count(*)
FROM drug_exposure d JOIN observation_period o USING (person_id)
WHERE d.drug_exposure_start_date NOT BETWEEN o.observation_period_start_date AND o.observation_period_end_date;

-- =====================================================================
-- R6. Réanimation (module icu, ajouté en v2)
-- =====================================================================

-- R6a. Passages en réanimation : patients, passages, patients de la cohorte FA
WITH cohorte AS (
    SELECT DISTINCT co.person_id
    FROM condition_occurrence co
    JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
    WHERE ca.ancestor_concept_id = 313217
)
SELECT count(DISTINCT vd.person_id)                                   AS patients_rea,
       count(*)                                                       AS passages_rea,
       count(DISTINCT vd.person_id) FILTER (WHERE vd.person_id IN (SELECT person_id FROM cohorte)) AS patients_fa_en_rea
FROM visit_detail vd;

-- R6b. Concordance entre le diagnostic codé et le rythme au scope
--      Standard : rythme (LOINC 8884-9) dont la valeur descend de 313217
WITH cohorte AS (
    SELECT DISTINCT co.person_id
    FROM condition_occurrence co
    JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
    WHERE ca.ancestor_concept_id = 313217
),
fa_scope AS (
    SELECT DISTINCT m.person_id
    FROM measurement m
    JOIN concept_ancestor ca ON ca.descendant_concept_id = m.value_as_concept_id
    WHERE m.measurement_concept_id = 3022318 AND ca.ancestor_concept_id = 313217
)
SELECT (SELECT count(*) FROM cohorte)                                         AS fa_codee,
       (SELECT count(*) FROM fa_scope)                                        AS fa_au_scope,
       (SELECT count(*) FROM cohorte WHERE person_id IN (SELECT person_id FROM fa_scope)) AS les_deux,
       (SELECT count(*) FROM fa_scope WHERE person_id NOT IN (SELECT person_id FROM cohorte)) AS scope_sans_code;

--      Source : itemid 220048 et libellé MIMIC commençant par « AF »
SELECT count(DISTINCT subject_id) AS fa_au_scope_source
FROM (SELECT person_id AS subject_id FROM measurement
      WHERE measurement_source_value = '220048' AND value_source_value LIKE 'AF%');

-- R6c. Contrôle de la fréquence : FC relevée au même instant que le rythme
--      (valeurs aberrantes exclues : 0 ou >= 300)
SELECT CASE WHEN r.value_as_concept_id = 313217 THEN 'FA'
            WHEN r.value_source_value LIKE 'SR%' THEN 'Rythme sinusal' END AS rythme,
       count(*)                                     AS releves,
       count(DISTINCT h.person_id)                  AS patients,
       median(h.value_as_number)                    AS fc_mediane,
       round(100.0 * avg((h.value_as_number > 110)::INT), 1) AS pct_fc_sup_110
FROM measurement h
JOIN measurement r ON r.person_id = h.person_id AND r.measurement_datetime = h.measurement_datetime
WHERE h.measurement_concept_id = 3027018 AND r.measurement_concept_id = 3022318
  AND h.value_as_number > 0 AND h.value_as_number < 300
  AND h.person_id IN (SELECT DISTINCT co.person_id FROM condition_occurrence co
                      JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
                      WHERE ca.ancestor_concept_id = 313217)
  AND (r.value_as_concept_id = 313217 OR r.value_source_value LIKE 'SR%')
GROUP BY 1 ORDER BY 1;
