"""CLI data constraints: complete spill, redaction, bounded display, no repeat call."""
import contextlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest


class OutputConstraints(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="x50-output-")
        self.root = Path(self.temporary.name)
        self.cli = runpy.run_path("assets/next/harness/nipa")
        self.emit = self.cli["output_result"]
        self.emit.__globals__["__file__"] = str(self.root / "nipa")

    def tearDown(self):
        self.temporary.cleanup()

    def output(self, data, full=False):
        stream = io.StringIO()
        with contextlib.redirect_stdout(stream):
            self.emit(data, full)
        return stream.getvalue()

    def test_complete_redacted_record_and_bounded_preview(self):
        source = {"status": "completed", "result": {"rows": [
            {"id": i, "title": "字幕" * 200, "cookie": "synthetic-private",
             "url": "https://example.test/media?token=synthetic-private"}
            for i in range(300)]}}
        safe = self.cli["redact"](source, ["synthetic-private"])
        displayed = self.output(safe)
        self.assertLessEqual(len(displayed.encode()), 24577)
        summary = json.loads(displayed)
        record = Path(summary["file"])
        self.assertEqual(json.loads(record.read_text()), safe)
        self.assertNotIn("synthetic-private", record.read_text())
        self.assertEqual(record.stat().st_mode & 0o777, 0o600)
        self.assertEqual(summary["bytes"], record.stat().st_size)
        self.assertEqual(summary["status"], "completed")
        self.assertEqual(len(list((self.root / "records").iterdir())), 1)

    def test_full_output_retains_result_without_spilling(self):
        source = {"rows": ["a" * 50000]}
        self.assertEqual(json.loads(self.output(source, True)), source)
        self.assertFalse((self.root / "records").exists())

    def test_broad_nested_objects_still_fit_display_budget(self):
        source = {"key" + str(i): {"nested" + str(j): ["字" * 1000] * 10
                                  for j in range(30)} for i in range(30)}
        self.assertLessEqual(len(self.output(source).encode()), 24577)
        source = 'value'
        for depth in range(5):
            source = {'长键' * 100 + str(i): source for i in range(8)}
        self.assertLessEqual(len(self.output(source).encode()), 24577)

    def test_preview_says_what_it_cut_and_where(self):
        # A long device list used to show its first three entries with no
        # mark, and read as the whole list (#1186).
        devices = [{"device_name": f"device-{i}", "online": i == 6,
                    "actions": ["x" * 4000]} for i in range(7)]
        summary = json.loads(self.output({"status": "completed",
                                          "result": {"devices": devices}}))
        shown = summary["preview"]["result"]["devices"]
        self.assertEqual(len(shown), 4)
        self.assertIn("4 more items, 7 in total", shown[-1])
        self.assertIn({"path": "result.devices", "shown": 3, "total": 7},
                      summary["truncated"])
        self.assertIn("partial", summary["next"])

    def test_preview_marks_cut_fields(self):
        source = {"result": {f"key{i}": "v" * 3000 for i in range(12)}}
        summary = json.loads(self.output(source))
        self.assertEqual(summary["preview"]["result"]["…"], "4 more fields, 12 in total")
        self.assertIn({"path": "result", "shown": 8, "total": 12}, summary["truncated"])

    def test_instruction_sizes_use_utf8_bytes_and_only_resident_memory(self):
        (self.root / 'AGENTS.md').write_text('字幕')
        memory = self.root / 'memory'
        memory.mkdir()
        (memory / 'preferences.md').write_text('偏好')
        (memory / 'MEMORY.md').write_text('索引')
        (memory / 'environment.md').write_text('按需读取' * 100)
        sizes = self.cli['instruction_sizes']()
        self.assertEqual(sizes['AGENTS.md']['bytes'], 6)
        self.assertEqual(sizes['AGENTS.md']['limitBytes'], 32768)
        self.assertEqual(sizes['memory']['residentBytes'], 12)

    def test_list_summary_leaves_out_defaults_and_keeps_what_differs(self):
        summary = self.cli['catalog_summary']({'actions': [
            {'id': 'a.read', 'effect': 'read', 'title': 'Read', 'available': True,
             'availabilityReason': None, 'requiredHostSetup': [], 'inputSchema': {}},
            {'id': 'b.run', 'effect': 'write', 'title': 'Run', 'available': False,
             'availabilityReason': 'Disabled.', 'requiredHostSetup': ['Enable it.'],
             'lifecycle': 'legacyRecovery', 'replacement': ['c.run']},
        ]})
        self.assertEqual(summary['actions'][0], {'id': 'a.read', 'effect': 'read', 'title': 'Read'})
        self.assertEqual(summary['actions'][1], {
            'id': 'b.run', 'effect': 'write', 'title': 'Run', 'available': False,
            'availabilityReason': 'Disabled.', 'requiredHostSetup': ['Enable it.'],
            'lifecycle': 'legacyRecovery', 'replacement': ['c.run']})

    def test_list_counts_families_and_names_what_needs_attention(self):
        summary = self.cli['catalog_summary']({'actions': [
            {'id': 'download.add', 'effect': 'write', 'title': 'Add', 'available': True,
             'availabilityReason': None, 'requiredHostSetup': []},
            {'id': 'download.delete', 'effect': 'destructive', 'title': 'Delete'},
            {'id': 'download.read', 'effect': 'read', 'title': 'Read'},
            {'id': 'mesh.devices', 'effect': 'read', 'title': 'Devices', 'available': False,
             'availabilityReason': 'Mesh is off.', 'requiredHostSetup': ['Turn on Mesh.']},
        ]})
        families = self.cli['family_summary'](summary)
        self.assertEqual(families['total'], 4)
        self.assertEqual(families['families'], [
            {'family': 'download', 'actions': 3, 'write': 1, 'destructive': 1, 'read': 1},
            {'family': 'mesh', 'actions': 1, 'read': 1, 'attention': [
                {'id': 'mesh.devices', 'available': False, 'availabilityReason': 'Mesh is off.',
                 'requiredHostSetup': ['Turn on Mesh.']}]},
        ])
        self.assertIn('describe FAMILY', families['next'])

    def test_family_list_of_a_large_catalog_stays_small(self):
        actions = [{'id': f'family{f}.a_fairly_long_action_name_{a}', 'effect': 'write',
                    'title': '一个相当长的动作标题，说明它做什么' * 2}
                   for f in range(60) for a in range(8)]
        summary = self.cli['catalog_summary']({'actions': actions})
        budget = self.cli['OUTPUT_BUDGET_BYTES']
        self.assertGreater(len(self.cli['compact'](summary).encode()), budget)
        families = self.cli['family_summary'](summary)
        self.assertLess(len(self.cli['compact'](families).encode()), budget // 4)

    def run_list(self, *flags):
        main = self.cli['main']
        names = main.__globals__
        catalog = {'actions': [
            {'id': 'download.add', 'effect': 'write', 'title': 'Add'},
            {'id': 'download.read', 'effect': 'read', 'title': 'Read'},
        ]}

        class Client:
            token = 'synthetic-token'
            device = None

            def catalog(self, full=True):
                return catalog if full else names['catalog_summary'](catalog)

        saved = names['Client'], names['sys'].argv
        names['Client'], names['sys'].argv = Client, ['nipa', 'list', *flags]
        try:
            stream = io.StringIO()
            with contextlib.redirect_stdout(stream):
                self.assertEqual(main(), 0)
        finally:
            names['Client'], names['sys'].argv = saved
        return json.loads(stream.getvalue())

    def test_list_defaults_to_families_and_actions_flag_lists_each(self):
        self.assertEqual(self.run_list()['families'],
                         [{'family': 'download', 'actions': 2, 'write': 1, 'read': 1}])
        self.assertEqual([a['id'] for a in self.run_list('--actions')['actions']],
                         ['download.add', 'download.read'])
        full = self.run_list('--full')
        self.assertNotIn('families', full)
        self.assertEqual(len(full['actions']), 2)


if __name__ == "__main__":
    unittest.main()
