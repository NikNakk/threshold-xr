import importlib.util
import unittest
from pathlib import Path

RELEASE = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('generate_forks', RELEASE / 'generate-forks.py')
generate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(generate)

PATCH = '''diff --git a/src/a.c b/src/a.c
--- a/src/a.c
+++ b/src/a.c
@@ -10,3 +10,9 @@ f(void)
 {
+   /* explain
+    * more */
+   int x = 1; /* trailing */
+   const char *url = "http://example/*not a comment*/";
+
+   return x; // done
    keep(); /* existing comment is context */
 }
@@ -20,2 +26,3 @@ g(void)
 {
+   y(); /* gone */
 }
diff --git a/tools/b.py b/tools/b.py
--- a/tools/b.py
+++ b/tools/b.py
@@ -1,2 +1,4 @@
 A = (
+    # a comment
+    "value",
 )
'''


class StripPatchCommentsTests(unittest.TestCase):
    def test_removes_added_comments_and_fixes_headers(self):
        result = generate.strip_patch_comments(PATCH)
        self.assertIn('@@ -10,3 +10,7 @@ f(void)', result)
        self.assertIn('+   int x = 1;\n', result)
        self.assertIn('+   const char *url = "http://example/*not a comment*/";', result)
        self.assertIn('+   return x;\n', result)
        self.assertIn('    keep(); /* existing comment is context */', result, 'context lines are untouched')
        self.assertNotIn('explain', result)
        self.assertIn('@@ -20,2 +24,3 @@ g(void)', result, 'later hunks shift by the removed lines')
        self.assertIn('@@ -1,2 +1,3 @@', result)
        self.assertNotIn('# a comment', result)
        self.assertIn('+    "value",', result)


if __name__ == '__main__':
    unittest.main()
