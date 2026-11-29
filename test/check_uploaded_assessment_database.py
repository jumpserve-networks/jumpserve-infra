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
    ):
        query((fixture.ROOT / "database" / name).read_text())

    assessment, next_assessment, lease, next_lease, version = (str(uuid4()) for _ in range(5))
    digest = "a" * 64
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


if __name__ == "__main__":
    main()
