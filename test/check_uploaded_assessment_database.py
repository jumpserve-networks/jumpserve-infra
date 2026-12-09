"""Verify uploaded jobs against the real private assessment functions."""

from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

import check_research_ideas_database as fixture


def main():
    fixture.bootstrap(include_deleted_at=False)
    query = fixture.query
    quote = fixture.sql_text
    owner, other = map(quote, (fixture.ACTOR, fixture.OTHER))
    query(f"""
      create schema auth;
      create table auth.users(id uuid primary key, is_anonymous boolean, banned_until timestamptz);
      create table auth.identities(user_id uuid references auth.users(id), provider text);
      insert into auth.users values ({owner}, false, null), ({other}, false, null);
      alter table storage.objects add column name text, add column created_at timestamptz;
    """)
    for name in (
        "202611110001_next_paper_intake.sql", "202611110002_assessment_deletion.sql",
        "202611210001_jumpserve_mcp_assessments.sql", "202611220001_jumpserve_skill_pdf_copies.sql",
        "202611220002_jumpserve_assessment_sources.sql", "202611220004_jumpserve_private_assessments.sql",
        "202611230001_jumpserve_private_evaluation_results.sql", "202611290002_jumpserve_uploaded_assessment_runs.sql",
        "202611290004_jumpserve_large_assessment_pdfs.sql", "202611300001_jumpserve_assessment_pdf_limit.sql",
    ):
        query((fixture.ROOT / "database" / name).read_text())

    assessment, next_assessment, lease, next_lease, version = (str(uuid4()) for _ in range(5))
    digest = "a" * 64
    assert query("select file_size_limit from storage.buckets where id='research-paper-uploads'") == "50000000"
    limit_source = f"""insert into research_skill_sources(id,owner_id,sha256,byte_count)
      values ('{uuid4()}', {owner}, '{digest}', 50000000)"""
    fixture.rejects(lambda: query(limit_source.replace("50000000", "50000001")))
    query(limit_source)
    query(f"""insert into research_skill_sources(id,owner_id,sha256,byte_count)
      values ('{assessment}', {other}, '{digest}', 23), ('{next_assessment}', {owner}, '{digest}', 23)""")
    enqueue = f"select research_queue_uploaded_assessment({other},'{assessment}')"
    assert not query(f"select research_queue_uploaded_assessment({owner},'{assessment}')", role="service_role")
    with ThreadPoolExecutor(2) as pool:
        assert list(pool.map(lambda _: query(enqueue, role="service_role"), range(2))) == ["queued", "queued"]
    claim = f"select assessment_id from research_claim_uploaded_assessment('{lease}','{version}')"
    for role in ("anon", "authenticated"):
        fixture.rejects(lambda: query(enqueue, role=role))
        fixture.rejects(lambda: query(claim, role=role))
        fixture.rejects(lambda: query("select * from research_uploaded_assessment_runs", role=role))
    assert query(claim, role="service_role") == assessment
    assert query(claim, role="service_role") == assessment
    assert query(enqueue, role="service_role") == "running"

    bundle = {
        "version": "jumpserve-assessment-v1",
        "paper": {"title": "Local PDF fixture", "domain": "Networking", "sha256": digest,
                  "byte_count": 23, "pdf_copy": True},
        "summary": "Queue persistence fixture.",
        "claims": [], "runs": [], "methods": [], "limitations": [],
        "skill_instructions": {"source": "supabase", "version_id": version, "sha256": "b" * 64},
    }
    finish = f"select research_finish_uploaded_assessment('{assessment}','{lease}','{'c' * 64}',{fixture.sql_json(bundle)})"
    assert not query(finish.replace(lease, next_lease), role="service_role")
    fixture.rejects(lambda: query(finish, role="service_role"))
    assert query(enqueue, role="service_role") == "running"
    assert query(f"select count(*) from research_skill_submissions where id='{assessment}'") == "0"
    query(f"""insert into storage.objects values
      (1,'research-paper-uploads','jumpserve-mcp/{assessment}.pdf',now())""")
    result = query(finish, role="service_role")
    assert result and query(finish, role="service_role") == result
    assert query(enqueue, role="service_role") == "completed"
    assert query(f"select owner_id from research_skill_submissions where id='{assessment}' and study_id is null") == fixture.OTHER
    assert query(f"select count(*) from research_skill_generator_results where assessment_id='{assessment}'") == "1"
    assert not query(f"select research_skill_shared('{assessment}')", role="anon")

    assert query(f"select research_queue_uploaded_assessment({owner},'{next_assessment}')", role="service_role") == "queued"
    assert not query(claim, role="service_role")
    assert query(claim.replace(lease, next_lease), role="service_role") == next_assessment
    query(f"update research_uploaded_assessment_runs set lease_expires_at=now()-interval '1 second' where assessment_id='{next_assessment}'")
    assert not query(claim, role="service_role")
    assert query(f"select status from research_uploaded_assessment_runs where assessment_id='{next_assessment}'") == "failed"
    print("PASS owner isolation, duplicate queue and lease delivery, private atomic save, and expired lease")

    visibility = fixture.ROOT / "database/202612020001_jumpserve_assessment_visibility.sql"
    query(visibility.read_text())
    assert query(
        f"select visibility is null from research_skill_submissions where id='{assessment}'"
    ) == "t"
    assert not query(f"select research_skill_shared('{assessment}')", role="anon")

    for choice in ("public", "private"):
        new_assessment, new_lease = (str(uuid4()) for _ in range(2))
        query(f"""insert into research_skill_sources(id,owner_id,sha256,byte_count)
          values ('{new_assessment}', {owner}, '{digest}', 23);
          insert into storage.objects values
          (2,'research-paper-uploads','jumpserve-mcp/{new_assessment}.pdf',now())
          on conflict (id) do update set name=excluded.name""")
        queue = f"select research_queue_uploaded_assessment({owner},'{new_assessment}','{choice}')"
        for role in ("anon", "authenticated"):
            fixture.rejects(lambda: query(queue, role=role))
        assert not query(queue.replace(owner, other), role="service_role")
        assert query(queue, role="service_role") == "queued"
        opposite = "private" if choice == "public" else "public"
        assert query(queue.replace(choice, opposite), role="service_role") == "visibility_conflict"
        shared = f"select research_skill_shared('{new_assessment}')"
        assert not query(shared, role="anon")
        assert query(claim.replace(lease, new_lease), role="service_role") == new_assessment
        saved = finish.replace(assessment, new_assessment).replace(lease, new_lease)
        result = query(saved, role="service_role")
        assert result and query(saved, role="service_role") == result
        assert query(queue, role="service_role") == "completed"
        assert query(f"select visibility from research_skill_submissions where id='{new_assessment}'") == choice
        public_result = query(shared, role="anon")
        if choice == "public":
            assert "Local PDF fixture" in public_result and "pdf_copy" not in public_result
        else:
            assert not public_result
    print("PASS immutable upload visibility, unchanged legacy access, and public PDF protection")

    query((fixture.ROOT / "database" / "202612090001_jumpserve_assessment_materials.sql").read_text())
    child, supported_lease, initial = (str(uuid4()) for _ in range(3))
    materials = fixture.sql_json({"clarification": "Use the original workload.", "target": {"claims": [{"id": "C1"}]}})
    resume = f"select research_queue_assessment_with_materials({owner},'{child}','{new_assessment}',{materials})"
    newer_claim = f"select assessment_id from research_claim_uploaded_assessment('{supported_lease}','{version}', true)"
    for role in ("anon", "authenticated"):
        fixture.rejects(lambda: query(resume, role=role))
        fixture.rejects(lambda: query(newer_claim, role=role))
    assert not query(resume.replace(owner, other), role="service_role")
    with ThreadPoolExecutor(2) as pool:
        assert list(pool.map(lambda _: query(resume, role="service_role"), range(2))) == ["queued", "queued"]
    assert query(resume.replace("original workload", "revised workload"), role="service_role") == "conflict"
    assert query(f"select sha256 from research_skill_sources where id='{child}'") == digest
    assert not query(claim, role="service_role")
    assert query(newer_claim, role="service_role") == child
    assert query(newer_claim, role="service_role") == child
    assert query(f"select resumed_from from research_uploaded_assessment_runs where assessment_id='{child}'") == new_assessment
    assert query(f"select visibility from research_uploaded_assessment_runs where assessment_id='{child}'") == "private"
    query(f"insert into storage.objects values (3,'research-paper-uploads','jumpserve-mcp/{child}.pdf',now())")
    parent_before = query(f"select bundle from research_skill_submissions where id='{new_assessment}'")
    child_result = query(finish.replace(assessment, child).replace(lease, supported_lease), role="service_role")
    assert child_result and query(resume, role="service_role") == "completed"
    assert query(f"select bundle from research_skill_submissions where id='{new_assessment}'") == parent_before
    assert not query(f"select research_skill_shared('{child}')", role="anon")
    assert query("select public from storage.buckets where id='research-assessment-materials'") == "f"
    query(f"insert into research_skill_sources values ('{initial}',{owner},'{digest}',23)")
    initial_materials = fixture.sql_json({"clarification": "Use the author dataset."})
    assert query(f"select research_queue_assessment_with_materials({owner},'{initial}','{initial}',{initial_materials})",
                 role="service_role") == "queued"
    assert query(f"select research_queue_uploaded_assessment({owner},'{initial}','public')", role="service_role") == "visibility_conflict"
    print("PASS supporting materials remain private and resume preserves the original assessment")

    migration = fixture.ROOT / "database/202612090002_jumpserve_materials_assessment_visibility.sql"
    query(migration.read_text())
    initial_queue = f"select research_queue_assessment_with_materials({owner},'{initial}','{initial}',{initial_materials}"
    assert query(initial_queue + ")", role="service_role") == "queued"
    assert query(initial_queue + ",'public')", role="service_role") == "visibility_conflict"
    legacy_lease = str(uuid4())
    assert query(newer_claim.replace(supported_lease, legacy_lease), role="service_role") == initial
    query(f"select research_fail_uploaded_assessment('{initial}','{legacy_lease}')", role="service_role")

    public_initial, public_followup = (str(uuid4()) for _ in range(2))
    query(f"insert into research_skill_sources values ('{public_initial}',{owner},'{digest}',23)")
    for material_id, source_id, material_inputs in (
        (public_initial, public_initial, initial_materials),
        (public_followup, public_initial, materials),
    ):
        material_lease = str(uuid4())
        publish = f"select research_queue_assessment_with_materials({owner},'{material_id}','{source_id}',{material_inputs},'public')"
        for role in ("anon", "authenticated"):
            fixture.rejects(lambda: query(publish, role=role))
            fixture.rejects(lambda: query("select supporting_materials from research_uploaded_assessment_runs", role=role))
        fixture.rejects(lambda: query(publish.replace("'public'", "'unlisted'"), role="service_role"))
        assert not query(publish.replace(owner, other), role="service_role")
        assert query(publish, role="service_role") == "queued"
        assert query(publish.replace("'public'", "'private'"), role="service_role") == "visibility_conflict"
        assert query(newer_claim.replace(supported_lease, material_lease), role="service_role") == material_id
        query(f"insert into storage.objects values (4,'research-paper-uploads','jumpserve-mcp/{material_id}.pdf',now())"
              " on conflict (id) do update set name=excluded.name")
        saved = finish.replace(assessment, material_id).replace(lease, material_lease)
        assert query(saved, role="service_role")
        assert query(publish, role="service_role") == "completed"
        public_result = query(f"select research_skill_shared('{material_id}')", role="anon")
        assert "Local PDF fixture" in public_result and "pdf_copy" not in public_result
        assert "supporting_materials" not in public_result and "clarification" not in public_result
    print("PASS public assessments with supporting materials, owner isolation, and immutable visibility")


if __name__ == "__main__":
    main()
