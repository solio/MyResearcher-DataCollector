"""合并剥离的业务门槛：没有导出记录就不许剥离。

判定标准由操作者给出：**没有导出过，剥离必须被拒绝**。
这里断言的是操作者能看到的那个结果（fleet_strip.run 返回的 checks），
不是内部实现细节，所以实现换了、只要行为对，这条测试仍然有效。
"""
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

APP = Path(__file__).resolve().parents[2] / "apps" / "http_backfill"
sys.path.insert(0, str(APP))
import fleet_strip  # noqa: E402

SCHEMA = """
CREATE TABLE merge_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL);
CREATE TABLE versions(instance_id TEXT,seq INTEGER,source TEXT,post_id TEXT,
  evidence_sha256 TEXT,payload TEXT,identity_sha256 TEXT,body_sha256 TEXT,PRIMARY KEY(instance_id,seq));
CREATE INDEX versions_post ON versions(source,post_id);
CREATE TABLE raw_evidence(instance_id TEXT,request_id INTEGER,sha256 TEXT,
  response_bytes INTEGER,descriptor TEXT,PRIMARY KEY(instance_id,request_id));
CREATE TABLE cursors(instance_id TEXT PRIMARY KEY,seq INTEGER NOT NULL DEFAULT 0);
CREATE TABLE pending(instance_id TEXT PRIMARY KEY,next_after INTEGER NOT NULL);
CREATE TABLE pending_posts(instance_id TEXT,source TEXT,post_id TEXT,
  PRIMARY KEY(instance_id,source,post_id));
CREATE TABLE selected(source TEXT,post_id TEXT,instance_id TEXT,seq INTEGER,
  PRIMARY KEY(source,post_id));
CREATE TABLE conflicts(source TEXT,post_id TEXT,kind TEXT,variants TEXT,
  PRIMARY KEY(source,post_id,kind));
"""


class StripGateTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="stripgate-")
        fleet = Path(self.root) / "fleet"
        (fleet / "raw").mkdir(parents=True)
        db = sqlite3.connect(fleet / "merge.sqlite3")
        db.executescript(SCHEMA)
        db.execute("INSERT INTO versions VALUES('inst',1,'eastmoney_guba','p1','e','{}','i','b')")
        db.execute("INSERT INTO cursors VALUES('inst',1)")
        db.execute("INSERT INTO merge_meta VALUES('storage',?)", (fleet_strip.MARK,))
        db.commit()
        db.close()
        (fleet / "collector.db").write_bytes(b"")          # 汇总库占位
        (fleet / "registry.json").write_text(json.dumps({"auto_sync": False, "nodes": []}), encoding="utf-8")
        (Path(self.root) / "collector.db").write_bytes(b"")  # 采集库占位

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def test_refuses_when_nothing_was_exported(self):
        """没有任何导出记录时，剥离必须拒绝，并明确说出原因。"""
        result = fleet_strip.run(self.root, "strip", stamp="t1", confirmed=True)
        self.assertFalse(result.get("ok"), "没有导出记录却允许了剥离")
        failed = [c for c in result.get("checks", []) if not c.get("ok")]
        self.assertTrue(failed, "拒绝了但没说原因")
        self.assertTrue(any("导出" in str(c.get("name")) or "导出" in str(c.get("detail")) for c in failed),
                        f"拒绝原因没有提到导出：{failed}")

    def test_refuses_when_export_is_stale(self):
        """导出过，但之后又合并了新数据——导出已经过期，同样必须拒绝。"""
        json.dump({"posts": 1, "journal": 1}, open(Path(self.root) / "fleet" / "export-record.json", "w"))
        db = sqlite3.connect(Path(self.root) / "fleet" / "merge.sqlite3")
        db.execute("INSERT INTO versions VALUES('inst',2,'eastmoney_guba','p2','e','{}','i','b')")
        db.commit()
        db.close()
        result = fleet_strip.run(self.root, "strip", stamp="t2", confirmed=True)
        self.assertFalse(result.get("ok"), "导出已过期却允许了剥离")
        failed = [c for c in result.get("checks", []) if not c.get("ok")]
        self.assertTrue(any("导出" in str(c.get("name")) + str(c.get("detail")) for c in failed),
                        f"拒绝原因没有提到导出：{failed}")


if __name__ == "__main__":
    unittest.main()
