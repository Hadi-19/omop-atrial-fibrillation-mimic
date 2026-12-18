-- =====================================================================
-- ETL MIMIC-IV demo 2.2 (modules hosp et icu) -> OMOP CDM 5.4 (sous-ensemble)
-- v2 : ajout de la réanimation (icustays -> VISIT_DETAIL,
--      fréquence cardiaque et rythme au scope -> MEASUREMENT)
-- Projet UE3 M2 INFOMED - Fibrillation atriale
--
-- Utilisation (depuis le dossier Entrepot_OMOP_FA) :
--     duckdb mimic_omop.duckdb < etl/build_omop.sql
-- Le script est reproductible : il reconstruit tout l'entrepôt depuis
-- les CSV sources et les tables d'alignement (etl/mappings/*.csv).
-- Chaque bloc renvoie à la règle Rabbit-in-a-Hat correspondante.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0. Sources (vues sur les CSV, rien n'est copié)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW src_patients      AS SELECT * FROM read_csv_auto('mimic-iv-clinical-database-demo-2.2/hosp/patients.csv.gz');
CREATE OR REPLACE VIEW src_admissions    AS SELECT * FROM read_csv_auto('mimic-iv-clinical-database-demo-2.2/hosp/admissions.csv.gz');
CREATE OR REPLACE VIEW src_diagnoses_icd AS SELECT * FROM read_csv_auto('mimic-iv-clinical-database-demo-2.2/hosp/diagnoses_icd.csv.gz', types={'icd_code':'VARCHAR'});
CREATE OR REPLACE VIEW src_labevents     AS SELECT * FROM read_csv_auto('mimic-iv-clinical-database-demo-2.2/hosp/labevents.csv.gz');
CREATE OR REPLACE VIEW src_prescriptions AS SELECT * FROM read_csv_auto('mimic-iv-clinical-database-demo-2.2/hosp/prescriptions.csv.gz', types={'ndc':'VARCHAR'});
CREATE OR REPLACE VIEW src_icustays      AS SELECT * FROM read_csv_auto('mimic-iv-clinical-database-demo-2.2/icu/icustays.csv.gz');
-- chartevents compte environ 670 000 lignes : on ne garde que la fréquence
-- cardiaque (220045) et le rythme au scope (220048). Les itemid voisins
-- 220046 et 220047 sont des seuils d'alarme, pas des mesures.
CREATE OR REPLACE VIEW src_chartevents   AS SELECT * FROM read_csv_auto('mimic-iv-clinical-database-demo-2.2/icu/chartevents.csv.gz', types={'value':'VARCHAR'})
                                           WHERE itemid IN (220045, 220048);

-- Tables d'alignement (construites à la main sur Athena)
CREATE OR REPLACE TABLE map_diagnostics AS SELECT * FROM read_csv_auto('etl/mappings/diagnostics_cim_snomed.csv', types={'icd_code':'VARCHAR'});
CREATE OR REPLACE TABLE map_biologie    AS SELECT * FROM read_csv_auto('etl/mappings/biologie_itemid_loinc.csv');
CREATE OR REPLACE TABLE map_medicaments AS SELECT * FROM read_csv_auto('etl/mappings/medicaments_rxnorm.csv');
CREATE OR REPLACE TABLE map_unites      AS SELECT * FROM read_csv_auto('etl/mappings/unites_ucum.csv');
CREATE OR REPLACE TABLE map_reanimation AS SELECT * FROM read_csv_auto('etl/mappings/reanimation_itemid_loinc.csv');
CREATE OR REPLACE TABLE map_rythme      AS SELECT * FROM read_csv_auto('etl/mappings/rythme_scope_snomed.csv');

-- ---------------------------------------------------------------------
-- 1. PERSON  (patients + origine déclarée dans admissions : la dernière
--    valeur renseignée, en écartant UNKNOWN et les refus de réponse)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE person AS
WITH derniere_race AS (
    SELECT subject_id, race
    FROM src_admissions
    QUALIFY row_number() OVER (
        PARTITION BY subject_id
        ORDER BY (race IN ('UNKNOWN','UNABLE TO OBTAIN','PATIENT DECLINED TO ANSWER')), admittime DESC) = 1
)
SELECT
    p.subject_id::BIGINT                                   AS person_id,
    CASE p.gender WHEN 'M' THEN 8507 WHEN 'F' THEN 8532 ELSE 0 END AS gender_concept_id,
    (p.anchor_year - p.anchor_age)::INTEGER                AS year_of_birth,   -- dates décalées ; 91 = âge plafonné
    NULL::INTEGER                                          AS month_of_birth,
    NULL::INTEGER                                          AS day_of_birth,
    NULL::TIMESTAMP                                        AS birth_datetime,
    CASE
        WHEN r.race LIKE 'WHITE%' THEN 8527
        WHEN r.race LIKE 'BLACK%' THEN 8516
        WHEN r.race LIKE 'ASIAN%' THEN 8515
        ELSE 0
    END                                                    AS race_concept_id,
    0                                                      AS ethnicity_concept_id,  -- simplification
    NULL::INTEGER AS location_id, NULL::INTEGER AS provider_id, NULL::INTEGER AS care_site_id,
    p.subject_id::VARCHAR                                  AS person_source_value,
    p.gender                                               AS gender_source_value,
    0                                                      AS gender_source_concept_id,
    r.race                                                 AS race_source_value,
    0                                                      AS race_source_concept_id,
    NULL::VARCHAR                                          AS ethnicity_source_value,
    0                                                      AS ethnicity_source_concept_id
FROM src_patients p
LEFT JOIN derniere_race r USING (subject_id);

-- ---------------------------------------------------------------------
-- 2. OBSERVATION_PERIOD  (du premier au dernier séjour)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE observation_period AS
SELECT
    row_number() OVER (ORDER BY subject_id)::BIGINT AS observation_period_id,
    subject_id::BIGINT                              AS person_id,
    min(admittime)::DATE                            AS observation_period_start_date,
    max(dischtime)::DATE                            AS observation_period_end_date,
    32817                                           AS period_type_concept_id   -- EHR
FROM src_admissions
GROUP BY subject_id;

-- ---------------------------------------------------------------------
-- 3. VISIT_OCCURRENCE  (admissions ; recodage n -> 1 de admission_type)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE visit_occurrence AS
SELECT
    hadm_id::BIGINT                     AS visit_occurrence_id,
    subject_id::BIGINT                  AS person_id,
    CASE
        WHEN admission_type = 'EU OBSERVATION' THEN 9203                                   -- Emergency Room Visit
        WHEN admission_type IN ('DIRECT OBSERVATION','AMBULATORY OBSERVATION') THEN 9202   -- Outpatient Visit
        ELSE 9201                                                                          -- Inpatient Visit
    END                                 AS visit_concept_id,
    admittime::DATE                     AS visit_start_date,
    admittime                           AS visit_start_datetime,
    dischtime::DATE                     AS visit_end_date,
    dischtime                           AS visit_end_datetime,
    32817                               AS visit_type_concept_id,   -- EHR
    NULL::INTEGER AS provider_id, NULL::INTEGER AS care_site_id,
    admission_type                      AS visit_source_value,
    0                                   AS visit_source_concept_id,
    0                                   AS admitted_from_concept_id,
    admission_location                  AS admitted_from_source_value,
    0                                   AS discharged_to_concept_id,
    discharge_location                  AS discharged_to_source_value,
    NULL::BIGINT                        AS preceding_visit_occurrence_id
FROM src_admissions;

-- ---------------------------------------------------------------------
-- 3 bis. VISIT_DETAIL  (icustays : un passage en réanimation par ligne,
--        rattaché au séjour hospitalier par hadm_id)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE visit_detail AS
SELECT
    stay_id::BIGINT                     AS visit_detail_id,
    subject_id::BIGINT                  AS person_id,
    32037                               AS visit_detail_concept_id,   -- Intensive Care
    intime::DATE                        AS visit_detail_start_date,
    intime                              AS visit_detail_start_datetime,
    greatest(intime, outtime)::DATE     AS visit_detail_end_date,
    greatest(intime, outtime)           AS visit_detail_end_datetime,
    32817                               AS visit_detail_type_concept_id,  -- EHR
    NULL::INTEGER AS provider_id, NULL::INTEGER AS care_site_id,
    first_careunit                      AS visit_detail_source_value,
    0                                   AS visit_detail_source_concept_id,
    0                                   AS admitted_from_concept_id,
    first_careunit                      AS admitted_from_source_value,
    last_careunit                       AS discharged_to_source_value,
    0                                   AS discharged_to_concept_id,
    NULL::BIGINT                        AS preceding_visit_detail_id,
    NULL::BIGINT                        AS parent_visit_detail_id,
    hadm_id::BIGINT                     AS visit_occurrence_id
FROM src_icustays;

-- ---------------------------------------------------------------------
-- 4. CONDITION_OCCURRENCE  (diagnoses_icd ; date = entrée du séjour)
--    Tous les diagnostics sont chargés ; code non aligné -> concept 0
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE condition_occurrence AS
SELECT
    row_number() OVER (ORDER BY d.subject_id, d.hadm_id, d.seq_num)::BIGINT AS condition_occurrence_id,
    d.subject_id::BIGINT                          AS person_id,
    coalesce(m.concept_id, 0)                     AS condition_concept_id,
    a.admittime::DATE                             AS condition_start_date,   -- MIMIC ne date pas les diagnostics
    a.admittime                                   AS condition_start_datetime,
    NULL::DATE                                    AS condition_end_date,
    NULL::TIMESTAMP                               AS condition_end_datetime,
    32817                                         AS condition_type_concept_id,  -- EHR
    CASE WHEN d.seq_num = 1 THEN 32902 ELSE 32908 END AS condition_status_concept_id, -- principal / secondaire
    NULL::VARCHAR                                 AS stop_reason,
    NULL::INTEGER                                 AS provider_id,
    d.hadm_id::BIGINT                             AS visit_occurrence_id,
    NULL::BIGINT                                  AS visit_detail_id,
    d.icd_code                                    AS condition_source_value,  -- code brut, sans point
    0                                             AS condition_source_concept_id,
    d.seq_num::VARCHAR                            AS condition_status_source_value
FROM src_diagnoses_icd d
JOIN src_admissions a USING (hadm_id)
LEFT JOIN map_diagnostics m
       ON m.icd_code = d.icd_code AND m.icd_version = d.icd_version;  -- bon vocabulaire grâce à icd_version

-- ---------------------------------------------------------------------
-- 5. MEASUREMENT  (labevents ; itemid -> LOINC par table manuelle)
--    Tous les examens sont chargés ; itemid non aligné -> concept 0
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE measurement AS
SELECT
    l.labevent_id::BIGINT              AS measurement_id,
    l.subject_id::BIGINT               AS person_id,
    coalesce(b.concept_id, 0)          AS measurement_concept_id,
    l.charttime::DATE                  AS measurement_date,
    l.charttime                        AS measurement_datetime,
    NULL::VARCHAR                      AS measurement_time,
    32817                              AS measurement_type_concept_id,  -- EHR
    NULL::INTEGER                      AS operator_concept_id,
    l.valuenum                         AS value_as_number,
    NULL::INTEGER                      AS value_as_concept_id,
    coalesce(u.unit_concept_id, 0)     AS unit_concept_id,
    l.ref_range_lower                  AS range_low,
    l.ref_range_upper                  AS range_high,
    NULL::INTEGER                      AS provider_id,
    l.hadm_id::BIGINT                  AS visit_occurrence_id,          -- vide si prélèvement hors séjour
    NULL::BIGINT                       AS visit_detail_id,
    l.itemid::VARCHAR                  AS measurement_source_value,
    0                                  AS measurement_source_concept_id,
    l.valueuom                         AS unit_source_value,
    0                                  AS unit_source_concept_id,
    l.value                            AS value_source_value,
    NULL::BIGINT                       AS measurement_event_id,
    NULL::INTEGER                      AS meas_event_field_concept_id
FROM src_labevents l
LEFT JOIN map_biologie b ON b.itemid = l.itemid
LEFT JOIN map_unites  u ON u.unit_source_value = l.valueuom
UNION ALL
-- Réanimation : fréquence cardiaque (valeur numérique) et rythme au scope
-- (valeur texte transcodée en concept SNOMED quand c'est une FA ou un flutter).
-- Identifiants décalés de 10^9 pour ne pas croiser ceux de labevents.
SELECT
    (1000000000 + row_number() OVER (ORDER BY c.subject_id, c.charttime, c.itemid))::BIGINT,
    c.subject_id::BIGINT,
    r.concept_id,
    c.charttime::DATE, c.charttime, NULL::VARCHAR,
    32817, NULL::INTEGER,
    CASE WHEN c.itemid = 220045 THEN c.valuenum END,   -- FC brute ; les 0 sont filtrés dans les requêtes
    CASE WHEN c.itemid = 220048 THEN coalesce(y.concept_id, 0) END,
    r.unit_concept_id,
    NULL::DOUBLE, NULL::DOUBLE, NULL::INTEGER,
    c.hadm_id::BIGINT,
    c.stay_id::BIGINT,                                 -- lien vers VISIT_DETAIL
    c.itemid::VARCHAR, 0,
    c.valueuom, 0,
    trim(c.value),
    NULL::BIGINT, NULL::INTEGER
FROM src_chartevents c
JOIN map_reanimation r ON r.itemid = c.itemid
LEFT JOIN map_rythme y ON y.valeur_source = trim(c.value);

-- ---------------------------------------------------------------------
-- 6. DRUG_EXPOSURE  (prescriptions ; libellé -> ingrédient RxNorm)
--    Toutes les prescriptions sont chargées ; libellé non aligné -> 0
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE drug_exposure AS
SELECT
    row_number() OVER (ORDER BY p.subject_id, p.starttime, p.drug)::BIGINT AS drug_exposure_id,
    p.subject_id::BIGINT               AS person_id,
    coalesce(m.concept_id, 0)          AS drug_concept_id,
    p.starttime::DATE                  AS drug_exposure_start_date,
    p.starttime                        AS drug_exposure_start_datetime,
    CASE WHEN p.stoptime IS NULL OR p.stoptime < p.starttime
         THEN p.starttime::DATE ELSE p.stoptime::DATE END AS drug_exposure_end_date,  -- fin vide ou incohérente -> début
    CASE WHEN p.stoptime IS NULL OR p.stoptime < p.starttime
         THEN p.starttime ELSE p.stoptime END             AS drug_exposure_end_datetime,
    p.stoptime::DATE                   AS verbatim_end_date,   -- date de fin d'origine conservée
    32817                              AS drug_type_concept_id,  -- EHR
    NULL::VARCHAR AS stop_reason, NULL::INTEGER AS refills, NULL::DOUBLE AS quantity,
    NULL::INTEGER AS days_supply, NULL::VARCHAR AS sig,
    0                                  AS route_concept_id,
    NULL::VARCHAR                      AS lot_number,
    NULL::INTEGER                      AS provider_id,
    p.hadm_id::BIGINT                  AS visit_occurrence_id,
    NULL::BIGINT                       AS visit_detail_id,
    p.drug                             AS drug_source_value,
    0                                  AS drug_source_concept_id,
    p.route                            AS route_source_value,
    p.dose_unit_rx                     AS dose_unit_source_value
FROM src_prescriptions p
LEFT JOIN map_medicaments m ON m.drug = p.drug;

-- ---------------------------------------------------------------------
-- 7. Mini-vocabulaire : CONCEPT et CONCEPT_ANCESTOR
--    (sous-ensemble d'Athena limité aux concepts utilisés)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE concept AS
SELECT * FROM (VALUES
    (8507,  'MALE',                    'Gender',      'Gender',    'Gender',          'S'),
    (8532,  'FEMALE',                  'Gender',      'Gender',    'Gender',          'S'),
    (8527,  'White',                   'Race',        'Race',      'Race',            'S'),
    (8516,  'Black or African American','Race',       'Race',      'Race',            'S'),
    (8515,  'Asian',                   'Race',        'Race',      'Race',            'S'),
    (9201,  'Inpatient Visit',         'Visit',       'Visit',     'Visit',           'S'),
    (9202,  'Outpatient Visit',        'Visit',       'Visit',     'Visit',           'S'),
    (9203,  'Emergency Room Visit',    'Visit',       'Visit',     'Visit',           'S'),
    (32037, 'Intensive Care',          'Visit',       'Visit',     'Visit',           'S'),
    (32817, 'EHR',                     'Type Concept','Type Concept','Type Concept',  'S'),
    (32902, 'Primary diagnosis',       'Condition Status','Condition Status','Condition Status','S'),
    (32908, 'Secondary diagnosis',     'Condition Status','Condition Status','Condition Status','S')
) t(concept_id, concept_name, domain_id, vocabulary_id, concept_class_id, standard_concept)
UNION ALL SELECT DISTINCT concept_id, concept_name, 'Condition',   'SNOMED', 'Clinical Finding', 'S' FROM map_diagnostics
UNION ALL SELECT DISTINCT concept_id, concept_name, 'Measurement', 'LOINC',  'Lab Test',         'S' FROM map_biologie
UNION ALL SELECT DISTINCT concept_id, concept_name, 'Drug',        'RxNorm', 'Ingredient',       'S' FROM map_medicaments
UNION ALL SELECT DISTINCT unit_concept_id, unit_concept_name, 'Unit', 'UCUM', 'Unit', 'S' FROM map_unites WHERE unit_concept_id <> 0
UNION ALL SELECT DISTINCT concept_id, concept_name, 'Measurement', 'LOINC', 'Clinical Observation', 'S' FROM map_reanimation
UNION ALL SELECT DISTINCT unit_concept_id, unit_concept_name, 'Unit', 'UCUM', 'Unit', 'S' FROM map_reanimation WHERE unit_concept_id <> 0;

-- Hiérarchie : chaque concept est son propre ancêtre (niveau 0),
-- + les 3 sous-types de FA vérifiés sur Athena (onglet Hierarchy de 313217).
-- Le flutter (314665) n'est PAS un descendant de 313217.
CREATE OR REPLACE TABLE concept_ancestor AS
SELECT concept_id AS ancestor_concept_id, concept_id AS descendant_concept_id,
       0 AS min_levels_of_separation, 0 AS max_levels_of_separation
FROM concept
UNION ALL
SELECT 313217, d, 1, 1 FROM (VALUES (4154290), (4232697), (4141360)) t(d);  -- paroxystique, persistante, chronique

-- ---------------------------------------------------------------------
-- 8. Nettoyage : on retire les vues sources, l'entrepôt ne contient
--    que les tables OMOP et les tables d'alignement
-- ---------------------------------------------------------------------
DROP VIEW src_patients; DROP VIEW src_admissions; DROP VIEW src_diagnoses_icd;
DROP VIEW src_labevents; DROP VIEW src_prescriptions;
DROP VIEW src_icustays; DROP VIEW src_chartevents;

-- ---------------------------------------------------------------------
-- 9. Contrôles qualité
-- ---------------------------------------------------------------------
SELECT 'person' AS table_omop, count(*) AS lignes FROM person
UNION ALL SELECT 'observation_period', count(*) FROM observation_period
UNION ALL SELECT 'visit_occurrence',   count(*) FROM visit_occurrence
UNION ALL SELECT 'visit_detail',       count(*) FROM visit_detail
UNION ALL SELECT 'condition_occurrence', count(*) FROM condition_occurrence
UNION ALL SELECT 'measurement',        count(*) FROM measurement
UNION ALL SELECT 'drug_exposure',      count(*) FROM drug_exposure;

-- Contrôle 1 : les 100 patients de la liste fournie avec la démo sont présents
SELECT 'patients de demo_subject_id absents de person' AS controle, count(*) AS anomalies
FROM read_csv_auto('mimic-iv-clinical-database-demo-2.2/demo_subject_id.csv') d
WHERE d.subject_id NOT IN (SELECT person_id FROM person)
UNION ALL
-- Contrôle 2 : aucun code aligné ne doit recevoir le concept 0
SELECT 'diagnostics alignés restés à 0', count(*)
FROM condition_occurrence co
JOIN map_diagnostics m ON m.icd_code = co.condition_source_value
WHERE co.condition_concept_id = 0
UNION ALL
SELECT 'mesures alignées restées à 0', count(*)
FROM measurement me
JOIN map_biologie b ON b.itemid::VARCHAR = me.measurement_source_value
WHERE me.measurement_concept_id = 0
UNION ALL
SELECT 'prescriptions alignées restées à 0', count(*)
FROM drug_exposure de
JOIN map_medicaments m ON m.drug = de.drug_source_value
WHERE de.drug_concept_id = 0
UNION ALL
-- Contrôle 3 : aucune date de fin antérieure à la date de début
SELECT 'séjours avec fin avant début', count(*) FROM visit_occurrence WHERE visit_end_date < visit_start_date
UNION ALL
SELECT 'prescriptions avec fin avant début', count(*) FROM drug_exposure WHERE drug_exposure_end_date < drug_exposure_start_date
UNION ALL
-- Contrôle 4 : chaque passage en réanimation et chaque relevé de scope
-- se rattache à un séjour hospitalier existant
SELECT 'passages en réa sans séjour parent', count(*) FROM visit_detail
WHERE visit_occurrence_id NOT IN (SELECT visit_occurrence_id FROM visit_occurrence)
UNION ALL
SELECT 'relevés de scope sans passage en réa', count(*) FROM measurement
WHERE measurement_source_value IN ('220045','220048')
  AND visit_detail_id NOT IN (SELECT visit_detail_id FROM visit_detail)
UNION ALL
SELECT 'passages en réa avec fin avant début', count(*) FROM visit_detail WHERE visit_detail_end_date < visit_detail_start_date;
