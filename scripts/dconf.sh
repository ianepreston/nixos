#!/usr/bin/env nu

let repo_root = (git -C $env.FILE_PWD rev-parse --show-toplevel | str trim)

def parse_dump [] {
	lines
	| split list --split before --regex '^\[.*\]$'
	| skip 1 # we assume there's no global section.
	| each { |group| {
		name:     ($group | first | parse '[{name}]' | get 0.name),
		contents: ($group | skip 1 | parse '{key}={value}' | transpose --header-row --as-record)
	} }
	| transpose --header-row --as-record
}

def format_dump [] {
	($in
		| transpose name contents
		| where contents != {} # filter out empty sections, as dconf2nix chokes on these.
		| update contents { transpose key value | format pattern "{key}={value}" | str join "\n" }
		| format pattern "[{name}]\n{contents}" | str join "\n\n"
	) + "\n" # dconf2nix requires a trailing newline.
}

dconf dump /
	| parse_dump
	# filter out state & automatically inferred stuff.
	| (reject
    'org/gnome/Console'
    'org/gnome/control-center'
    "org/gnome/desktop/background"
    "org/gnome/desktop/input-sources"
    'org/gnome/software'
		'org/gnome/desktop/interface'
		'org/gtk/settings/file-chooser'
	)
	| upsert 'com/github/wwmm/easyeffects/streamoutputs' { default {} | reject --ignore-errors 'output-device' }
	| upsert 'com/github/wwmm/easyeffects/streaminputs'  { default {} | reject --ignore-errors 'input-device' }
	| format_dump
	| dconf2nix
	| nixfmt
  | save -f ($repo_root | path join "modules/desktop/_gnome/dconf.nix")
