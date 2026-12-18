# Path predicates shared by the backup policy (app-state.nix), the
# recovery manifest (recovery.nix) and their fixtures, so every surface
# agrees on what restic treats as a literal path and what an exclusion can
# reach.
#
# restic reads `services.restic.backups.server.exclude` from an exclude file:
# each line is trimmed, expanded for `$VAR`, a leading `!` negates it, and
# `*`, `?`, `[...]`, `\` and `**` are pattern syntax; a pattern without a
# leading `/` matches at any depth. Restore `--include` arguments use the
# same matcher. A restore or policy path is therefore only safe to compare
# as a string when it contains none of that syntax.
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

  # How exclusion pattern `e` can reach literal restore path `r`:
  #   covers: `e` may match `r` or one of its ancestors, so the snapshot may
  #           lack `r` itself;
  #   under:  `e` may match something strictly below `r`, which `--delete`
  #           then removes from the live tree.
  # Conservative: a component with any pattern syntax matches every name, a
  # `**` matches any depth from there on, and a relative pattern matches
  # anywhere. A negated (`!`) line only re-includes, so it reaches nothing.
  reach =
    e: r:
    let
      pat = lib.trim e;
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
