# Path predicates shared by the backup policy (app-state.nix), the
# recovery manifest (recovery.nix) and their fixtures, so every surface
# agrees on what restic treats as a literal path and what an exclusion can
# reach.
#
# restic reads `services.restic.backups.server.exclude` from an exclude file.
# It splits the file into lines (dropping a line-ending `\r`), trims each,
# skips empty and `#` lines, expands `$VAR`, treats a leading `!` as a
# negation and `*`, `?`, `[...]`, `\` and `**` as pattern syntax, and cleans
# the result like filepath.Clean (`.`, `..`, `//`, trailing `/`). A pattern
# without a leading `/` matches at any depth. Restore `--include` arguments
# use the same matcher.
#
# Nothing here emulates that pipeline. `excludeLines` splits list elements
# into the lines restic reads, and `lineProblem` refuses any line whose
# meaning depends on a step this matcher does not model (trimming,
# comments, expansion, cleaning, control characters), so `reach` only ever
# sees lines restic uses verbatim.
{ lib }:
let
  components = p: lib.filter (c: c != "") (lib.splitString "/" p);
  # Any character restic (or the exclude file's line parsing) gives meaning.
  patternChar = c: builtins.match ''.*[][*?\\$[:space:]].*'' c != null;
  plainComponent = c: c != "." && c != ".." && !patternChar c;
in
rec {
  # `a` equals `b` or lies under it, on a path-component boundary.
  within = a: b: a == b || lib.hasPrefix "${b}/" a;

  # Absolute, normalized and free of pattern syntax: `/a/b`, never `/a/`,
  # `/a//b`, `/a/../b`, `/a*` or `/a b`.
  isLiteralPath = p: builtins.match "(/[^/]+)+" p != null && lib.all plainComponent (components p);

  # The same for a path relative to a state directory. A leading `!` is
  # refused too, so no subpath can read as a negated exclude line.
  isLiteralSubpath =
    p:
    builtins.match "[^/]+(/[^/]+)*" p != null
    && !lib.hasPrefix "!" p
    && lib.all plainComponent (components p);

  # The lines restic reads from one exclusion list element, a line-ending
  # `\r` dropped as its line reader does. Empty lines are skipped by restic.
  excludeLines = e: lib.filter (l: l != "") (map (lib.removeSuffix "\r") (lib.splitString "\n" e));

  # Why restic would not use line `l` verbatim, or null when it does. A
  # negated line is checked on what follows the `!`.
  lineProblem =
    l:
    let
      body = lib.removePrefix "!" l;
      bodyComponents = lib.splitString "/" body;
    in
    if builtins.match ".*[[:cntrl:]].*" l != null then
      "contains a control character (tab, carriage return or similar)"
    else if builtins.match "[[:space:]].*|.*[[:space:]]" l != null then
      "has leading or trailing whitespace, which restic's exclude-file reader trims"
    else if lib.hasPrefix "#" l then
      "is a comment line in restic's exclude file"
    else if body == "" || builtins.match "[[:space:]].*" body != null then
      "negates nothing usable"
    else if lib.hasInfix "$" l then
      "contains `$`, which restic expands from the environment"
    else if lib.any (c: c == "." || c == "..") bodyComponents then
      "has a `.` or `..` component, which restic cleans away"
    else if lib.hasInfix "//" body then
      "contains `//`, which restic cleans away"
    else if body != "/" && lib.hasSuffix "/" body then
      "ends in `/`, which restic cleans away"
    else
      null;

  # How one canonical exclusion line `e` (`lineProblem e == null`) can
  # reach literal restore path `r`:
  #   covers: `e` may match `r` or one of its ancestors, so the snapshot may
  #           lack `r` itself;
  #   under:  `e` may match something strictly below `r`, which `--delete`
  #           then removes from the live tree.
  # Conservative: a component with any pattern syntax matches every name, a
  # `**` matches any depth from there on, and a relative pattern matches
  # anywhere. A negated (`!`) line only puts back into the snapshot what an
  # earlier line excluded; more data in the snapshot never makes `--delete`
  # remove live data, so it reaches nothing.
  reach =
    e: r:
    let
      pat = e;
      pc = components pat;
      rc = components r;
      starstar = lib.lists.findFirstIndex (c: c == "**") null pc;
      head = if starstar == null then pc else lib.take starstar pc;
      n = lib.min (lib.length head) (lib.length rc);
      prefixMatches = lib.all (
        i: patternChar (lib.elemAt head i) || lib.elemAt head i == lib.elemAt rc i
      ) (lib.range 0 (n - 1));
    in
    if lib.hasPrefix "!" pat then
      {
        covers = false;
        under = false;
      }
    else if !lib.hasPrefix "/" pat then
      {
        covers = true;
        under = true;
      }
    else if starstar != null then
      {
        covers = prefixMatches;
        under = prefixMatches;
      }
    else
      {
        covers = prefixMatches && lib.length pc <= lib.length rc;
        under = prefixMatches && lib.length pc > lib.length rc;
      };
}
