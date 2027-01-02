import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "next-version.py")


class NotesTest(unittest.TestCase):
    def release(self, *messages):
        """The version and the notes of a release with these commits after v1.2.3."""
        with tempfile.TemporaryDirectory() as folder:
            def git(*args):
                names = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"]
                subprocess.run(["git", *names, *args], cwd=folder, check=True, capture_output=True)

            git("init", "-q")
            git("commit", "-q", "--allow-empty", "-m", "feat: the release before")
            git("tag", "v1.2.3")
            for message in messages:
                git("commit", "-q", "--allow-empty", "-m", message)
            notes = os.path.join(folder, "notes.md")
            result = subprocess.run([sys.executable, SCRIPT, "--notes", notes], cwd=folder, check=True, capture_output=True, text=True)
            with open(notes, encoding="utf-8") as handle:
                return result.stdout.strip(), handle.read()

    def test_internal_changes_are_left_out(self):
        internal = [f"{kind}(core): hidden" for kind in ("build", "chore", "ci", "docs", "refactor", "style", "test")]
        version, notes = self.release("feat(marks): a pen", "fix: a wrong colour", "perf: quicker pages", *internal)
        self.assertEqual(version, "1.3.0")
        self.assertEqual(notes, "### Features\n- **marks:** a pen\n\n### Fixes\n- a wrong colour\n\n### Performance\n- quicker pages\n")

    def test_a_release_without_news_says_one_plain_sentence(self):
        version, notes = self.release("refactor(core): hidden", "test: hidden", "ci: hidden")
        self.assertEqual(version, "1.2.4")
        self.assertEqual(notes, "- Small improvements behind the scenes.\n")

    def test_breaking_changes_are_told_whatever_their_type(self):
        version, notes = self.release("refactor(history)!: old versions can't be read any more", "build: new tools\n\nBREAKING CHANGE: needs iOS 18")
        self.assertEqual(version, "2.0.0")
        self.assertIn("**BREAKING** **history:** old versions can't be read any more", notes)
        self.assertIn("**BREAKING** new tools", notes)

    def test_other_commits_still_show(self):
        version, notes = self.release("Say hello")
        self.assertEqual(version, "1.2.4")
        self.assertEqual(notes, "### Other\n- Say hello\n")


if __name__ == "__main__":
    unittest.main()
