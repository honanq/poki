"""Offline regression tests for the pinned PiSwift preparation script."""
import contextlib
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).with_name("prepare-ios17-dependencies.py")
SPEC = importlib.util.spec_from_file_location("prepare_ios17_dependencies", SCRIPT)
PREPARE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PREPARE)


class PreparationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.checkout = self.root / PREPARE.CHECKOUT
        (self.checkout / ".git").mkdir(parents=True)
        self.originals = {"Package.swift": (
            '// swift-tools-version: 6.2\n'
            'platforms: [.macOS(.v15), .iOS(.v18)],\n'
            '.package(url: "https://example.invalid/Other", from: "18.0.0")\n'
        ).encode()}
        for target in PREPARE.BUILD_TARGETS:
            (self.checkout / "Sources" / target).mkdir(parents=True)
        for index, relative in enumerate(PREPARE.MUTEX_FILES):
            self.originals[relative] = (
                '// Original upstream license / port notice.\n'
                + ('import Foundation\n' if index % 2 else '')
                + 'import Synchronization\n'
                + 'let mutex = Mutex<State>(State())\n'
                + 'func run<R>(_ body: (inout sending State) throws -> sending R) '
                + 'rethrows -> sending R { try mutex.withLock(body) }\n'
            ).encode()
        for relative, content in self.originals.items():
            (self.checkout / relative).write_bytes(content)
        self.helper = Path(__file__).parents[1] / "compat/PokiLegacyMutex.swift"
        path = self.root / PREPARE.HELPER
        path.parent.mkdir(parents=True)
        path.write_bytes(self.helper.read_bytes())
        self.head = PREPARE.REVISION
        self.staged = b""
        self.extra_status = b""
        self.calls = []
        self.mock_git = patch.object(PREPARE, "git", side_effect=self.git)
        self.mock_git.start()
        self.addCleanup(self.mock_git.stop)

    def git(self, directory, *args):
        self.calls.append(args)
        if args == ("rev-parse", "HEAD"):
            return (self.head + "\n").encode()
        if args == ("rev-parse", "--show-toplevel"):
            return str(self.checkout).encode()
        if args[:2] == ("diff", "--cached"):
            return self.staged
        if args[0] == "status":
            status = self.extra_status
            for relative, original in self.originals.items():
                if (self.checkout / relative).read_bytes() != original:
                    status += b" M " + relative.encode() + b"\0"
            for relative in PREPARE.HELPER_FILES:
                if (self.checkout / relative).exists():
                    status += b"?? " + relative.encode() + b"\0"
            return status
        if args[0] == "show":
            revision, relative = args[1].split(":", 1)
            self.assertEqual(revision, PREPARE.REVISION)
            return self.originals[relative]
        self.fail(f"Unexpected git operation: {args}")

    def prepare(self):
        return PREPARE.prepare(self.root)

    def test_full_patch_and_second_run_are_exact(self):
        checkout, count = self.prepare()
        self.assertEqual(checkout, self.checkout)
        self.assertEqual(count, 12)
        for relative in PREPARE.MUTEX_FILES:
            source = (checkout / relative).read_text()
            self.assertNotIn("Synchronization", source)
            self.assertIsNone(PREPARE.MUTEX.search(source))
            self.assertIn("PokiLegacyMutex<State>", source)
            self.assertEqual(source.count("import Foundation\n"), 1)
            self.assertIn("Original upstream license / port notice.", source)
            self.assertIn("(inout sending State) throws -> sending R", source)
            self.assertIn("mutex.withLock(body)", source)
        for relative in PREPARE.HELPER_FILES:
            self.assertEqual((checkout / relative).read_bytes(), self.helper.read_bytes())
        manifest = (checkout / "Package.swift").read_text()
        self.assertIn(".macOS(.v15), .iOS(.v17)", manifest)
        self.assertIn('from: "18.0.0"', manifest)
        before = {p: p.stat().st_mtime_ns for p in checkout.rglob("*.swift")}
        self.assertEqual(self.prepare()[1], 0)
        self.assertEqual(before, {p: p.stat().st_mtime_ns for p in before})
        self.assertFalse(any(c[0] in ("checkout", "reset", "fetch") for c in self.calls))

    def test_wrong_revision_is_rejected_before_writing(self):
        self.head = "0" * 40
        with self.assertRaisesRegex(RuntimeError, "pinned revision"):
            self.prepare()
        self.assertEqual((self.checkout / "Package.swift").read_bytes(), self.originals["Package.swift"])

    def test_tampered_source_is_not_overwritten(self):
        path = self.checkout / PREPARE.MUTEX_FILES[-1]
        path.write_bytes(path.read_bytes() + b"// local change\n")
        with self.assertRaisesRegex(RuntimeError, "neither original nor"):
            self.prepare()
        self.assertEqual((self.checkout / "Package.swift").read_bytes(), self.originals["Package.swift"])
        self.assertTrue(path.read_bytes().endswith(b"// local change\n"))

    def test_different_existing_helper_is_rejected(self):
        self.prepare()
        path = self.checkout / PREPARE.HELPER_FILES[-1]
        path.write_bytes(b"// unexpected helper\n")
        with self.assertRaisesRegex(RuntimeError, "helper differs"):
            self.prepare()
        self.assertEqual(path.read_bytes(), b"// unexpected helper\n")

    def test_unexpected_mutex_file_is_rejected(self):
        (self.checkout / "Sources/PiSwiftMCP/New.swift").write_text("import Synchronization\n")
        with self.assertRaisesRegex(RuntimeError, "inventory differs"):
            self.prepare()

    def test_staged_or_unrelated_changes_are_rejected(self):
        self.staged = b"Package.swift\n"
        with self.assertRaisesRegex(RuntimeError, "staged changes"):
            self.prepare()
        self.staged = b""
        self.extra_status = b" M LICENSE\0"
        with self.assertRaisesRegex(RuntimeError, "unexpected local changes"):
            self.prepare()

    def test_interrupted_patch_can_resume(self):
        relative = PREPARE.MUTEX_FILES[0]
        (self.checkout / relative).write_bytes(
            PREPARE.patched_source(relative, self.originals[relative]))
        self.assertEqual(self.prepare()[1], 11)
        self.assertEqual(self.prepare()[1], 0)

    def test_manifest_and_extra_synchronization_api_fail_closed(self):
        with self.assertRaisesRegex(RuntimeError, "manifest"):
            PREPARE.patched_source("Package.swift", b"platforms: [.iOS(.v19)]\n")
        with self.assertRaisesRegex(RuntimeError, "Unaudited Synchronization"):
            PREPARE.patched_source(PREPARE.MUTEX_FILES[0],
                                  b"import Synchronization\nlet x = Synchronization.Mutex(0)\n")

    def test_symlinks_are_rejected(self):
        path = self.checkout / PREPARE.HELPER_FILES[0]
        path.symlink_to(self.root / PREPARE.HELPER)
        with self.assertRaisesRegex(RuntimeError, "helper differs"):
            self.prepare()

    def test_main_does_not_print_raw_os_errors(self):
        with patch.object(PREPARE, "prepare", side_effect=OSError("secret URL")):
            with contextlib.redirect_stderr(io.StringIO()) as output:
                self.assertEqual(PREPARE.main(), 1)
        self.assertNotIn("secret URL", output.getvalue())

    def test_swift_helper_keeps_ownership_and_transfer_contract(self):
        helper = self.helper.read_text()
        for required in ("Value: ~Copyable", ": ~Copyable, @unchecked Sendable",
                         "consuming sending Value", "Result: ~Copyable",
                         "(inout sending Value) throws -> sending Result",
                         ") rethrows -> sending Result", "defer { lock.unlock() }",
                         "value.deinitialize(count: 1)", "value.deallocate()"):
            self.assertIn(required, helper)
        self.assertNotIn("nonisolated(unsafe)", helper)
        self.assertNotIn("Value: Sendable", helper)


if __name__ == "__main__":
    unittest.main()
