Entrepôt OMOP FA (projet UE3, M2 IBM)
=========================================

Objectif : Construction d'un mini-entrepôt de données de santé au format OMOP CDM v5.4 centré sur la fibrillation atriale (FA) à partir de MIMIC-IV Demo v2.2 (modules hosp et icu), et évaluation de l'apport de la standardisation terminologique.   

Architecture & Outils : Profilage (White Rabbit), spécification ETL (Rabbit-in-a-Hat), alignement terminologique (Athena : SNOMED CT, LOINC, RxNorm, UCUM), implémentation ELT (DuckDB), restitution (Streamlit).   

Résultats clés : Élimination des faux positifs liés au flutter atrial grâce à la hiérarchie SNOMED CT (concept_ancestor), fusion transparente CIM-9 / CIM-10 et croisement avec le monitoring de réanimation.   

Reproduction en 3 commandes :
Bash
# 1. Placer le dossier mimic-iv-clinical-database-demo-2.2/ à la racine
# 2. Construire l'entrepôt OMOP et exécuter les contrôles qualité
duckdb mimic_omop.duckdb < etl/build_omop.sql
# 3. Lancer le tableau de bord interactif
Lancer le tableau de bord
  python3 -m venv .venv
  source .venv/bin/activate
  pip install -r app/requirements.txt
  streamlit run app/dashboard.py
  puis ouvrir http://localhost:8501

Le dossier .venv est propre à chaque ordinateur : ne pas le copier, le recréer avec les
commandes ci-dessus.

