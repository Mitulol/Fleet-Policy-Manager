"""Replays the TLC counterexamples from spec/ against the real handler.

Needs a throwaway Postgres and Redis:
    COMPLIANCE_DSN=... REDIS_URL=... python -m pytest tests
"""
import asyncio
import sys
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "shared"), str(ROOT / "services" / "compliance")]

from app import main  # noqa: E402
from app.db import create_pool  # noqa: E402
from fleetcommon.events import (  # noqa: E402
    POLICY_DELETED, POLICY_PUBLISHED, POLICY_UPDATED,
    EventConsumer, EventPublisher, build_event, make_redis,
)


def event(kind, pid, version, mode):
    return build_event(kind, "test", {
        "policy_id": pid, "name": "p", "target_group": "g",
        "version": version, "settings": {"mode": mode},
    })


def run(scenario):
    async def wrapper():
        pool = main.state["pool"] = await create_pool(main.POSTGRES_DSN)
        pid = str(uuid.uuid4())
        try:
            await scenario(pid)
            return await pool.fetchrow(
                "SELECT version, settings::text AS settings, active "
                "FROM policy_expectations WHERE policy_id = $1", pid)
        finally:
            await pool.execute("DELETE FROM policy_expectations WHERE policy_id = $1", pid)
            await pool.close()
    return asyncio.run(wrapper())


def test_older_update_does_not_overwrite_newer_settings():
    async def scenario(pid):
        await main._handle_event(event(POLICY_UPDATED, pid, 2, "new"))
        await main._handle_event(event(POLICY_PUBLISHED, pid, 1, "old"))
    row = run(scenario)
    assert row["version"] == 2
    assert "new" in row["settings"]


def test_late_publish_does_not_revive_deleted_policy():
    async def scenario(pid):
        await main._handle_event(event(POLICY_PUBLISHED, pid, 1, "a"))
        await main._handle_event(event(POLICY_DELETED, pid, 1, "a"))
        await main._handle_event(event(POLICY_PUBLISHED, pid, 1, "a"))
    assert run(scenario)["active"] is False


def test_delete_applied_before_publish_stays_deleted():
    async def scenario(pid):
        await main._handle_event(event(POLICY_DELETED, pid, 1, "a"))
        await main._handle_event(event(POLICY_PUBLISHED, pid, 1, "a"))
    assert run(scenario)["active"] is False


def test_publish_reclaimed_after_a_crash_stays_deleted():
    """One consumer takes the publish and dies; another handles the delete first."""
    async def scenario(pid):
        client = make_redis(main.REDIS_URL)
        stream, group = f"test:{pid}", "g"
        consumer = EventConsumer(client, group, "survivor", main._handle_event,
                                 stream=stream, block_ms=100, reclaim_idle_ms=50)
        publisher = EventPublisher(client, source="test", stream=stream)
        payload = event(POLICY_PUBLISHED, pid, 1, "a")["payload"]
        try:
            await consumer.ensure_group()
            await publisher.publish(POLICY_PUBLISHED, payload)
            await client.xreadgroup(group, "crashed", {stream: ">"}, count=1)  # never acked
            await publisher.publish(POLICY_DELETED, payload)
            await consumer._read_new()
            await asyncio.sleep(0.1)
            await consumer._reclaim_abandoned()
            assert (await client.xpending(stream, group))["pending"] == 0
        finally:
            await client.delete(stream)
            await client.aclose()
    assert run(scenario)["active"] is False
