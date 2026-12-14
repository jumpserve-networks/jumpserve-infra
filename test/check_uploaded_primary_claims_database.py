"""Verify the hosted primary claim checkpoint and atomic completion in Postgres."""

from uuid import uuid4

import check_uploaded_assessment_database as uploads


def main():
    uploads.main()
    fixture = uploads.fixture
    query = fixture.query
    for migration in (
        "202611300002_jumpserve_uploaded_assessment_progress.sql",
        "202612120001_jumpserve_uploaded_primary_claims.sql",
        "202612140001_jumpserve_uploaded_assessment_finalization.sql",
    ):
        query((fixture.ROOT / "database" / migration).read_text())

    assessment, lease, version = (str(uuid4()) for _ in range(3))
    digest = "a" * 64
    query(f"""insert into research_skill_sources(id,owner_id,sha256,byte_count)
      values ('{assessment}','{fixture.ACTOR}','{digest}',23);
      insert into storage.objects values (10,'research-paper-uploads','jumpserve-mcp/{assessment}.pdf',now());""")
    assert query(f"select research_queue_uploaded_assessment('{fixture.ACTOR}','{assessment}','private')",
                 role="service_role") == "queued"
    claim_run = f"select assessment_id from research_claim_uploaded_assessment_with_claims('{lease}','{version}')"
    assert query(claim_run, role="service_role") == assessment
    assert query(claim_run, role="service_role") == assessment

    identity = {"id": "queue", "page": 3, "claim": "Queue occupancy remains bounded.",
                "criterion": "Check maximum occupancy under matched load."}
    inventory = [{**identity, "scope": "The original queue implementation and workload."}]
    bundle = {
        "version": "jumpserve-assessment-v1",
        "paper": {"title": "Local PDF fixture", "domain": "Networking", "sha256": digest,
                  "byte_count": 23, "pdf_copy": True},
        "summary": "Coverage persistence fixture.",
        "claims": [{**identity, "outcome": "untested", "finding": "The testbed lacks the queue implementation."}],
        "runs": [], "methods": [], "limitations": [],
        "skill_instructions": {"source": "supabase", "version_id": version, "sha256": "b" * 64},
    }
    coverage = [{"id": "queue", "outcome": "untested", "design": "Compare occupancy under matched load.",
                 "attempts": [{"mode": "scoped", "status": "ruled_out", "detail": "The emulator lacks its scheduler.",
                               "run_ids": []}], "blocker": "Missing queue implementation."}]
    checkpoint = f"""select research_record_uploaded_primary_claims(
      '{assessment}','{lease}',{fixture.sql_json(inventory)})"""
    legacy_finish = f"""select research_finish_uploaded_assessment(
      '{assessment}','{lease}','{'c' * 64}',{fixture.sql_json(bundle)})"""

    def finish(assessment_bundle=bundle, claim_coverage=coverage, using_lease=lease):
        return query(f"""select research_finish_uploaded_assessment_with_claims(
          '{assessment}','{using_lease}','{'c' * 64}',{fixture.sql_json(assessment_bundle)},
          {fixture.sql_json(claim_coverage)})""", role="service_role")

    for role in ("anon", "authenticated"):
        fixture.rejects(lambda: query(claim_run, role=role))
        fixture.rejects(lambda: query(checkpoint, role=role))
        fixture.rejects(lambda: query("select * from research_uploaded_assessment_claims", role=role))
    fixture.rejects(lambda: query(legacy_finish, role="service_role"))
    assert not finish()
    assert query(checkpoint.replace(lease, str(uuid4())), role="service_role") == "f"
    assert query(checkpoint, role="service_role") == "t"
    assert query(checkpoint, role="service_role") == "t"
    assert query(checkpoint.replace("original queue", "modified queue"), role="service_role") == "f"
    fixture.rejects(lambda: query(legacy_finish, role="service_role"))
    assert not finish(claim_coverage=[])
    fixture.rejects(lambda: finish({**bundle, "skill_instructions": {"source": "bundled"}}))
    where = f"where assessment_id='{assessment}'"
    assert query("select count(evaluation) from research_uploaded_assessment_claims " + where) == "0"
    assert query("select status from research_uploaded_assessment_runs " + where) == "running"
    recovery_lease = str(uuid4())
    recover = f"select research_claim_uploaded_finalization('{assessment}','{recovery_lease}')"
    for role in ("anon", "authenticated"):
        fixture.rejects(lambda: query(recover, role=role))
    assert query(recover, role="service_role") == "f"
    original = query("select (owner_id, started_at, guidance_version_id) from research_uploaded_assessment_runs " + where)
    query(f"select research_fail_uploaded_assessment('{assessment}','{lease}')", role="service_role")
    assert query(recover, role="service_role") == "t"
    assert query(recover, role="service_role") == "t"
    assert query(recover.replace(recovery_lease, str(uuid4())), role="service_role") == "f"
    assert query("select (owner_id, started_at, guidance_version_id) from research_uploaded_assessment_runs " + where) == original
    assert not finish()
    assert query(checkpoint.replace(lease, recovery_lease), role="service_role") == "t"
    result = finish(using_lease=recovery_lease)
    assert result and finish(using_lease=recovery_lease) == result
    assert not finish(claim_coverage=[{**coverage[0], "blocker": "Changed after save."}], using_lease=recovery_lease)
    assert query(recover, role="service_role") == "f"
    assert query("select count(*) from research_skill_generator_results " + where) == "1"
    assert query("select status from research_uploaded_assessment_runs " + where) == "completed"
    assert query("select evaluation->>'outcome' from research_uploaded_assessment_claims " + where) == "untested"
    print("PASS primary-claim lease, private immutable checkpoint, and atomic assessment completion")


if __name__ == "__main__":
    main()
