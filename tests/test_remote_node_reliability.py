"""Tests for remote-node timestamping and offline logging."""

import json
import logging
import os
import sys
import threading
import time
from unittest.mock import Mock, patch

import numpy as np

ROOT = os.path.join(os.path.dirname(__file__), "..")
sys.path.insert(0, ROOT)
sys.path.insert(0, os.path.join(ROOT, "remote-node"))

import remote_node  # noqa: E402
from telemetry_sender import TransportHandler  # noqa: E402

HALF_S = 500_000_000


class FakeQueue:
    def __init__(self):
        self.items = []

    def qsize(self):
        return len(self.items)

    def put(self, item):
        self.items.append(item)


class Counter:
    def __init__(self):
        self.value = 0


def run_callbacks(now_values, statuses=None, full_at=()):
    q, counter = FakeQueue(), Counter()
    clock = {"t_last": None, "n_last": 0, "period_ns": float(HALF_S), "epoch": 0}
    events = {"other_status": 0, "last_status": None, "queue_full_drops": 0,
              "steps": 0, "last_step_ms": 0.0}
    overflow = Mock(value=0)
    overflow.get_lock.return_value = threading.Lock()
    statuses = statuses or [None] * len(now_values)
    for i, (now, status) in enumerate(zip(now_values, statuses)):
        q.qsize = (lambda: remote_node.MAX_QUEUE_SIZE) if i in full_at else (lambda: 0)
        with patch.object(remote_node.time, "time_ns", return_value=now):
            remote_node.callback(np.zeros((4, 1)), 4, None, status, q, clock,
                                 HALF_S, counter, events, overflow)
    return q.items, events, overflow, clock


class TestChunkTimestamps:
    def test_jitter_does_not_bend_spacing(self):
        rng = np.random.default_rng(0)
        t0 = 1_000 * 10**9
        nows = [t0 + k * HALF_S + int(rng.uniform(-2e8, 2e8)) for k in range(400)]
        items, events, _, _ = run_callbacks(nows)
        spacing = np.diff([ts for _, ts, _, _ in items])
        assert np.max(np.abs(spacing - HALF_S)) < 1.5e6
        assert events["steps"] == 0

    def test_tracks_sound_card_drift_without_jumps(self):
        t0 = 1_000 * 10**9
        true_period = HALF_S * (1 + 100e-6)
        nows = [t0 + int(k * true_period) for k in range(3000)]
        items, events, _, clock = run_callbacks(nows)
        stamps = np.array([ts for _, ts, _, _ in items], dtype=float)
        assert events["steps"] == 0
        assert abs(stamps[-1] - nows[-1]) < 5e6
        assert abs(clock["period_ns"] / true_period - 1) < 5e-6
        assert np.max(np.abs(np.diff(stamps) - true_period)) < 1e5

    def test_steps_on_audio_gap(self):
        t0 = 1_000 * 10**9
        nows = [t0, t0 + HALF_S, t0 + 2 * HALF_S + 3_500_000_000]
        items, events, _, _ = run_callbacks(nows)
        assert items[2][1] == nows[2]
        assert [epoch for _, _, _, epoch in items] == [0, 0, 1]
        assert events["steps"] == 1

    def test_learned_rate_survives_a_step(self):
        t0 = 1_000 * 10**9
        true_period = HALF_S * (1 + 100e-6)
        nows = [t0 + int(k * true_period) for k in range(3000)]
        nows += [nows[-1] + 4 * 10**9 + int(k * true_period) for k in range(1, 4)]
        items, events, _, clock = run_callbacks(nows)
        assert events["steps"] == 1
        assert abs(clock["period_ns"] / true_period - 1) < 5e-6
        assert abs(items[-1][1] - nows[-1]) < 1e6

    def test_steps_on_clock_jump(self):
        t0 = 1_000 * 10**9
        hour = 3600 * 10**9
        nows = [t0, t0 + HALF_S, t0 + 2 * HALF_S + hour]
        items, events, _, _ = run_callbacks(nows)
        assert items[2][1] == nows[2]
        assert events["steps"] == 1

    def test_dropped_chunk_keeps_timeline_and_raw_counter(self):
        t0 = 1_000 * 10**9
        nows = [t0 + k * HALF_S for k in range(4)]
        items, events, _, _ = run_callbacks(nows, full_at={2})
        assert events["queue_full_drops"] == 1
        assert [n for _, _, n, _ in items] == [0, 1, 3]
        assert [ts for _, ts, _, _ in items] == [t0, t0 + HALF_S, t0 + 3 * HALF_S]

    def test_overflow_counted_without_logging(self, caplog):
        status = Mock(input_overflow=True)
        with caplog.at_level(logging.DEBUG):
            _, _, overflow, _ = run_callbacks([10**12, 10**12 + HALF_S], [status, status])
        assert overflow.value == 2
        assert caplog.records == []


class TestSeriesIds:
    def test_series_id_stable_across_chunks(self):
        sys.path.insert(0, os.path.join(ROOT, "master-node"))
        from correlation import DataHandler, ScalarTS
        from processors import SignalProcessor

        with open(os.path.join(ROOT, "remote-node", "dag_files", "pi-1.json")) as f:
            processor = SignalProcessor(json.load(f))
        handler = DataHandler()
        rng = np.random.default_rng(0)
        ids = []
        for chunk_index in range(2):
            message = remote_node.audio_message(
                rng.normal(0, 1000, 22050), 10**18 + chunk_index * HALF_S,
                chunk_index, 0, "Dance_Cave",
            )
            ids.append(sorted(
                handler.get_instance_id("remote_node/sound-pi-1", out["metadata"], ScalarTS)
                for out in processor.process(message)
            ))
        assert len(ids[0]) == 2
        assert ids[0] == ids[1]


class FakeTransport:
    def __init__(self):
        self.connected = False
        self.sent = []

    def is_connected(self):
        return self.connected

    def send(self, topic, message):
        self.sent.append(message)
        return True


class TestOfflineLogging:
    def test_logs_once_counts_drops_and_flushes(self, caplog):
        transport = FakeTransport()
        handler = TransportHandler(transport, "t", "node", enable_heartbeat=False,
                                   offline_buffer_size=10)
        handler.is_connected = True
        handler._running = True
        thread = threading.Thread(target=handler.publisher, daemon=True)
        with caplog.at_level(logging.INFO, logger="telemetry_sender"):
            thread.start()
            for i in range(25):
                handler.publish_message({"i": i})
            deadline = time.time() + 10
            while handler.messages_buffered < 25 and time.time() < deadline:
                time.sleep(0.05)
            transport.connected = True
            deadline = time.time() + 5
            while handler.offline_buffer and time.time() < deadline:
                time.sleep(0.05)
            handler._running = False
            thread.join(timeout=2)

        messages = [r.getMessage() for r in caplog.records]
        assert sum(m.startswith("Offline") for m in messages) == 1
        assert not any(m.startswith("Still offline") for m in messages)
        assert any(m.startswith("Back online") and "15 dropped" in m for m in messages)
        assert handler.messages_dropped == 15
        assert [m["i"] for m in transport.sent] == list(range(15, 25))
