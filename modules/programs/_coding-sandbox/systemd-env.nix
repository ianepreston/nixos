# Format one NAME=value assignment as a systemd unit Environment= item.
# Home Manager writes each item after `Environment=` verbatim, so spaces,
# quotes, backslashes, percent specifiers and newlines must be quoted/escaped.
{ lib }:
name: value:
let
  escape = {
    "\\" = "\\\\";
    "\"" = "\\\"";
    "\n" = "\\n";
    "\r" = "\\r";
    "\t" = "\\t";
    "%" = "%%";
  };
  escaped = lib.concatStrings (
    map (character: escape.${character} or character) (lib.stringToCharacters value)
  );
in
"\"${name}=${escaped}\""
