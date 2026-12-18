"""
Étape 5 - Utilisation tertiaire : tableau de bord de l'entrepôt OMOP (FA)
Lancement (depuis le dossier Entrepot_OMOP_FA) :
    streamlit run app/dashboard.py
"""
from pathlib import Path

import altair as alt
import duckdb
import pandas as pd
import streamlit as st

DB = Path(__file__).resolve().parent.parent / "mimic_omop.duckdb"
FA = 313217                                     # Atrial fibrillation (SNOMED)
ACO = {1310149: "warfarine", 43013024: "apixaban",
       40241331: "rivaroxaban", 40228152: "dabigatran etexilate"}
INR = 3022217                                   # LOINC 6301-6

st.set_page_config(page_title="Entrepôt OMOP - Fibrillation atriale", layout="wide")


@st.cache_resource
def connexion():
    return duckdb.connect(str(DB), read_only=True)


def sql(requete: str, params=None) -> pd.DataFrame:
    return connexion().execute(requete, params or []).df()


COHORTE_FA = f"""
    SELECT DISTINCT co.person_id
    FROM condition_occurrence co
    JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
    WHERE ca.ancestor_concept_id = {FA}
"""

st.title("Entrepôt OMOP CDM 5.4 - Fibrillation atriale (MIMIC-IV demo)")
st.caption(f"Base interrogée en direct : {DB.name}")

# --------------------------------------------------------------------- KPI
k = sql(f"""
    WITH fa AS ({COHORTE_FA}),
    aco AS (SELECT DISTINCT person_id FROM drug_exposure
            WHERE drug_concept_id IN ({",".join(map(str, ACO))}))
    SELECT (SELECT count(*) FROM person)                 AS patients,
           (SELECT count(*) FROM visit_occurrence)       AS sejours,
           (SELECT count(*) FROM fa)                     AS patients_fa,
           (SELECT count(*) FROM fa JOIN aco USING (person_id)) AS fa_anticoagules
""").iloc[0]
c1, c2, c3, c4 = st.columns(4)
c1.metric("Patients", int(k.patients))
c2.metric("Séjours", int(k.sejours))
c3.metric("Patients en FA", int(k.patients_fa))
c4.metric("FA sous anticoagulant oral",
          f"{int(k.fa_anticoagules)} ({100 * k.fa_anticoagules / k.patients_fa:.0f} %)")

onglets = st.tabs(["Cohorte FA", "Traitements", "Suivi INR d'un patient",
                   "Standard vs source", "Requête SQL libre"])

# ------------------------------------------------------------ Cohorte FA
with onglets[0]:
    g, d = st.columns(2)
    with g:
        st.subheader("Concepts SNOMED de la cohorte")
        st.dataframe(sql(f"""
            SELECT c.concept_name AS concept, co.condition_concept_id AS concept_id,
                   string_agg(DISTINCT co.condition_source_value, ', ') AS codes_CIM_sources,
                   count(DISTINCT co.person_id) AS patients
            FROM condition_occurrence co
            JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
            JOIN concept c ON c.concept_id = co.condition_concept_id
            WHERE ca.ancestor_concept_id = {FA}
            GROUP BY ALL ORDER BY patients DESC"""), hide_index=True)
        st.subheader("Sexe")
        sexe = sql(f"""
            SELECT c.concept_name AS sexe, count(*) AS patients
            FROM person p JOIN ({COHORTE_FA}) fa USING (person_id)
            JOIN concept c ON c.concept_id = p.gender_concept_id
            GROUP BY ALL""")
        st.bar_chart(sexe, x="sexe", y="patients")
    with d:
        st.subheader("Âge au premier diagnostic de FA")
        ages = sql(f"""
            SELECT co.person_id,
                   min(year(co.condition_start_date)) - any_value(p.year_of_birth) AS age
            FROM condition_occurrence co
            JOIN concept_ancestor ca ON ca.descendant_concept_id = co.condition_concept_id
            JOIN person p USING (person_id)
            WHERE ca.ancestor_concept_id = {FA}
            GROUP BY co.person_id""")
        ages["tranche"] = pd.cut(ages.age, bins=[0, 50, 60, 70, 80, 90, 120],
                                 labels=["<50", "50-59", "60-69", "70-79", "80-89", "90+"],
                                 right=False).astype(str)
        ordre = ["<50", "50-59", "60-69", "70-79", "80-89", "90+"]
        repartition = (ages.groupby("tranche").size().reindex(ordre, fill_value=0)
                       .rename("patients").reset_index())
        st.altair_chart(alt.Chart(repartition).mark_bar().encode(
            x=alt.X("tranche:N", sort=ordre, title="Tranche d'âge"),
            y=alt.Y("patients:Q", title="Patients")), use_container_width=True)
        st.caption(f"Âge médian : {ages.age.median():.1f} ans ".replace(".", ",")
                   + "(dates décalées ; âges > 89 ans plafonnés à 91 dans MIMIC)")

# ----------------------------------------------------------- Traitements
with onglets[1]:
    st.subheader("Anticoagulants oraux et amiodarone chez les patients en FA")
    st.bar_chart(sql(f"""
        SELECT c.concept_name AS ingredient, count(DISTINCT de.person_id) AS patients
        FROM drug_exposure de
        JOIN ({COHORTE_FA}) fa USING (person_id)
        JOIN concept c ON c.concept_id = de.drug_concept_id
        WHERE c.domain_id = 'Drug'
        GROUP BY ALL ORDER BY patients DESC"""), x="ingredient", y="patients")
    st.caption("Requête sur les concepts RxNorm (ingrédients). "
               "L'héparine et l'enoxaparine ne sont pas alignées (concept 0).")

# ------------------------------------------------------------- Suivi INR
with onglets[2]:
    patients_inr = sql(f"""
        SELECT m.person_id, count(*) AS n
        FROM measurement m JOIN ({COHORTE_FA}) fa USING (person_id)
        WHERE m.measurement_concept_id = {INR} AND m.value_as_number IS NOT NULL
        GROUP BY 1 ORDER BY n DESC""")
    choix = st.selectbox("Patient en FA (nombre de mesures d'INR)",
                         patients_inr.person_id,
                         format_func=lambda p: f"{p} ({int(patients_inr.set_index('person_id').n[p])} INR)")
    serie = sql(f"""
        SELECT measurement_datetime AS date, value_as_number AS INR
        FROM measurement
        WHERE person_id = ? AND measurement_concept_id = {INR} AND value_as_number IS NOT NULL
        ORDER BY 1""", [int(choix)])
    st.line_chart(serie, x="date", y="INR")
    warf = sql("""SELECT min(drug_exposure_start_date) AS debut, max(drug_exposure_end_date) AS fin,
                         count(*) AS prescriptions
                  FROM drug_exposure WHERE person_id = ? AND drug_concept_id = 1310149""",
               [int(choix)])
    if warf.prescriptions.iloc[0]:
        st.info(f"Warfarine : {int(warf.prescriptions.iloc[0])} prescriptions, "
                f"du {warf.debut.iloc[0]} au {warf.fin.iloc[0]} (dates décalées). "
                "Cible thérapeutique de l'INR : 2 à 3.")
    else:
        st.info("Pas de warfarine prescrite pour ce patient.")

# ---------------------------------------------------- Standard vs source
with onglets[3]:
    std = sql(f"SELECT count(*) AS n FROM ({COHORTE_FA})").n[0]
    src = sql("""SELECT count(DISTINCT person_id) AS n FROM condition_occurrence
                 WHERE condition_source_value LIKE 'I48%'
                    OR condition_source_value LIKE '4273%'""").n[0]
    a, b = st.columns(2)
    a.metric("Concept 313217 + descendants", int(std))
    b.metric("Codes sources I48* ou 427.3*", int(src), delta=int(src - std),
             delta_color="inverse")
    st.write("La différence correspond au(x) patient(s) n'ayant qu'un flutter "
             "(I48.92 / 427.32), regroupé avec la FA dans la CIM mais distinct dans SNOMED.")
    st.subheader("Couverture de la standardisation")
    st.dataframe(sql("""
        SELECT 'condition_occurrence' AS table_omop, count(*) AS lignes,
               round(100 * avg((condition_concept_id <> 0)::INT), 1) AS pct_standardise
        FROM condition_occurrence
        UNION ALL SELECT 'measurement', count(*), round(100 * avg((measurement_concept_id <> 0)::INT), 1)
        FROM measurement
        UNION ALL SELECT 'drug_exposure', count(*), round(100 * avg((drug_concept_id <> 0)::INT), 1)
        FROM drug_exposure"""), hide_index=True)

# ------------------------------------------------------ Requête SQL libre
with onglets[4]:
    st.write("Interrogez directement l'entrepôt (lecture seule). Tables : person, "
             "observation_period, visit_occurrence, visit_detail, condition_occurrence, measurement, "
             "drug_exposure, concept, concept_ancestor.")
    requete = st.text_area("Requête SQL", height=150, value=(
        "SELECT c.concept_name, count(*) AS n\n"
        "FROM condition_occurrence co\n"
        "JOIN concept c ON c.concept_id = co.condition_concept_id\n"
        "GROUP BY ALL ORDER BY n DESC;"))
    if st.button("Exécuter"):
        try:
            st.dataframe(sql(requete), hide_index=True)
        except Exception as e:  # erreur de syntaxe SQL affichée à l'utilisateur
            st.error(str(e))
