#!/usr/bin/env python3
"""Regression cases for the model-radar sizing and issue-deduplication policy."""

import http.client
import importlib.util
import json
import os
import re
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

SPEC = importlib.util.spec_from_file_location(
    "radar", Path(__file__).with_name("llm-radar.py")
)
assert SPEC and SPEC.loader
radar = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(radar)

TARGET = {
    "cacheTypeK": "q8_0",
    "cacheTypeV": "q8_0",
    "contextTokens": 131072,
    "incumbent": "old",
}


def alias_target(role, incumbent, context=131072, modalities=("text",)):
    return TARGET | {
        "role": role,
        "incumbent": incumbent,
        "contextTokens": context,
        "modalities": list(modalities),
        "nCpuMoeLayers": 0,
        "nGpuLayers": 99,
    }


# The fleet's evalTargets shape and incumbents, so the policy's comparators
# engage exactly as they do against the real export.
CONTRACTS = {
    "terra": {
        "residentBudgetMiB": 15360,
        "targets": {
            "code": alias_target("coding", "unsloth/Qwen3.8-27B-GGUF:UD-IQ3_XXS"),
            "text": alias_target("generalist", "ggml-org/gpt-oss-20b-GGUF:MXFP4"),
            "vision": alias_target(
                "vision",
                "Qwen/Qwen3-VL-8B-Instruct-GGUF:Q4_K_M",
                98304,
                ("text", "image"),
            ),
        },
    },
    "amos1": {
        "residentBudgetMiB": 7680,
        "targets": {
            "text": alias_target("generalist", "Qwen/Qwen3-8B-GGUF:Q4_K_M", 16384),
            "vision": alias_target(
                "vision",
                "Qwen/Qwen3-VL-4B-Instruct-GGUF:Q4_K_M",
                32768,
                ("text", "image"),
            ),
        },
    },
}

# Real configs, trimmed to the keys the classifier reads (HF, 2026-12-04).
QWEN3_8B = {
    "model_type": "qwen3",
    "num_hidden_layers": 36,
    "num_key_value_heads": 8,
    "head_dim": 128,
    "sliding_window": None,
    "use_sliding_window": False,
    "max_window_layers": 36,
}
GPT_OSS_20B = {
    "model_type": "gpt_oss",
    "num_hidden_layers": 24,
    "num_key_value_heads": 8,
    "head_dim": 64,
    "sliding_window": 128,
    "layer_types": ["sliding_attention", "full_attention"],
    "num_local_experts": 32,
}
QWEN3_CODER_30B = {
    "model_type": "qwen3_moe",
    "num_hidden_layers": 48,
    "num_key_value_heads": 4,
    "head_dim": 128,
    "sliding_window": None,
    "use_sliding_window": False,
    "num_experts": 128,
}
QWEN36_27B = {
    "model_type": "qwen3_5",
    "text_config": {
        "model_type": "qwen3_5_text",
        "num_hidden_layers": 64,
        "num_key_value_heads": 4,
        "head_dim": 256,
        "full_attention_interval": 4,
        "linear_num_key_heads": 16,
        "layer_types": ["linear_attention"] * 3 + ["full_attention"],
    },
}
QWEN3_VL_8B = {
    "model_type": "qwen3_vl",
    "text_config": {
        "model_type": "qwen3_vl_text",
        "num_hidden_layers": 36,
        "num_key_value_heads": 8,
        "head_dim": 128,
    },
}
DEEPSEEK_V3 = {
    "model_type": "deepseek_v3",
    "num_hidden_layers": 61,
    "num_key_value_heads": 128,
    "hidden_size": 7168,
    "num_attention_heads": 128,
    "kv_lora_rank": 512,
}


def scored(source, family, score):
    return {
        "source": source,
        "sourceUrl": "https://example.invalid/scores",
        "family": family,
        "canonicalFamily": radar.canonical_family(family),
        "role": radar.SOURCE_POLICIES[source]["role"],
        "publishedScores": {source: score},
    }


def shortlisted(leads, contracts=CONTRACTS):
    return [
        lead
        for lead in radar.review_leads(leads, contracts)
        if lead["status"] == "shortlisted"
    ]


def by_family(reviewed):
    return {lead["family"]: lead for lead in reviewed}


# Small, non-sensitive excerpts from the publishers' exports. Kept here so
# the existing Nix check copies the fixtures alongside the test module.
LIVE_CATEGORIES = {
    "Reasoning": ["theory_of_mind", "zebra_puzzle", "spatial", "logic_with_navigation"],
    "Coding": ["code_generation", "code_completion"],
    "Agentic Coding": ["javascript", "typescript", "python"],
    "Mathematics": ["AMPS_Hard", "integrals_with_game", "math_comp", "olympiad"],
    "Data Analysis": ["consecutive_events", "tablejoin", "tablereformat"],
    "Language": ["connections", "plot_unscrambling", "typos"],
    "IF": ["paraphrase", "simplify", "story_generation", "summarize"],
}
LIVE_CSV = """model,AMPS_Hard,code_completion,code_generation,connections,consecutive_events,integrals_with_game,javascript,logic_with_navigation,math_comp,olympiad,paraphrase,plot_unscrambling,python,simplify,spatial,story_generation,summarize,tablejoin,tablereformat,theory_of_mind,typescript,typos,zebra_puzzle
qwen3.6-27b,93.0,71.739,71.831,77.167,70.395,52.0,54.545,62.0,92.157,82.317,49.433,42.746,40.0,50.733,100.0,60.133,52.617,42.846,98.039,65.385,23.333,70.0,53.75
"""
SWE_DATA = {
    "leaderboards": [
        {
            "name": "Verified",
            "results": [
                {
                    "agent": "OpenHands",
                    "model_display": "Qwen3-Coder-480B-A35B-Instruct",
                    "name": "OpenHands + Qwen3-Coder-480B-A35B-Instruct",
                    "os_model": True,
                    "resolved": 69.6,
                    "tags": [
                        "Model: https://huggingface.co/Qwen/Qwen3-Coder-480B-A35B-Instruct",
                        "Org: Qwen",
                        "Org: OpenHands",
                        "System: Attempts - 1",
                    ],
                }
            ],
        }
    ]
}
BFCL_CSV = """Rank,Overall Acc,Model,Model Link,Total Cost ($)
4,72.38%,GLM-4.6 (FC thinking),https://huggingface.co/zai-org/GLM-4.6,4.64
"""
OCR_CSV = """Model,Open Source,Text Recognition,Text Referring,Text Spotting,Relation Extraction,Element Parsing,Mathematical Calculation,Visual Text Understanding,Knowledge Reasoning,Average Score,Link
Qwen2-VL-7B,Yes,72.1,47.9,17.5,82.5,25.5,25.4,78.4,61.5,51.4,https://arxiv.org/abs/2409.12191
"""
OLMO_README = """### Benchmark
<table><thead><tr><th></th><th>ArXiv</th><th>Old<br>scans<br>math</th><th>Tables</th><th>Old<br>scans</th><th>Headers<br>&<br>footers</th><th>Multi<br>column</th><th>Long<br>tiny<br>text</th><th>Base</th><th>Overall</th></tr></thead><tbody>
<tr><td>DeepSeek-OCR</td><td>77.2</td><td>73.6</td><td>80.2</td><td>33.3</td><td>96.1</td><td>66.4</td><td>79.4</td><td>99.8</td><td>75.7±1.0</td></tr>
</tbody></table>
### Installation
"""


class RadarTest(unittest.TestCase):
    def test_published_source_fixtures(self):
        url = "https://example.invalid/source"
        cases = [
            (
                radar.livebench_leads(LIVE_CSV, LIVE_CATEGORIES, url),
                "qwen3.6-27b",
                "generalist",
                "LiveBench global average",
                64.03,
            ),
            (
                radar.swe_leads(SWE_DATA, url),
                "Qwen3-Coder-480B-A35B-Instruct",
                "coding",
                "SWE-bench Verified resolved",
                69.6,
            ),
            (
                radar.bfcl_leads(BFCL_CSV, url),
                "GLM-4.6 (FC thinking)",
                "generalist",
                "BFCL v4 overall accuracy",
                72.38,
            ),
            (
                radar.ocrbench_leads(OCR_CSV, url),
                "Qwen2-VL-7B",
                "vision",
                "OCRBench v2 English average",
                51.4,
            ),
            (
                radar.olmocr_leads(OLMO_README, url),
                "DeepSeek-OCR",
                "vision",
                "olmOCR-Bench overall",
                75.7,
            ),
        ]
        for results, name, role, label, score in cases:
            with self.subTest(source=label):
                self.assertEqual(1, len(results))
                result = results[0]
                self.assertEqual(
                    (name, radar.canonical_family(name), role, url),
                    (
                        result["family"],
                        result["canonicalFamily"],
                        result["role"],
                        result["sourceUrl"],
                    ),
                )
                self.assertEqual(score, result["publishedScores"][label])

    def test_livebench_uses_published_default_release(self):
        with patch.object(
            radar,
            "fetch",
            side_effect=[
                "const [selectedDate, setSelectedDate] = useState('2026-06-25');",
                LIVE_CSV,
                LIVE_CATEGORIES,
            ],
        ) as fetch:
            result = radar.source_leads("livebench", radar.SOURCES["livebench"])
        self.assertTrue(result[0]["sourceUrl"].endswith("table_2026_06_25.csv"))
        self.assertTrue(
            fetch.call_args_list[2].args[0].endswith("categories_2026_06_25.json")
        )

    def test_bfcl_checks_version_and_deduplicates_template_variants(self):
        csv = (
            BFCL_CSV
            + "5,70.00%,GLM-4.6 (Prompt),https://huggingface.co/zai-org/GLM-4.6,4.64\n"
        )
        with patch.object(
            radar,
            "fetch",
            side_effect=["Berkeley Function Calling Leaderboard (BFCL) V4", csv],
        ):
            leads = radar.source_leads("bfcl", radar.SOURCES["bfcl"])
        self.assertEqual(2, len(leads))
        self.assertTrue(leads[0]["sourceUrl"].endswith("data_overall.csv"))
        reviewed = by_family(radar.review_leads(leads, CONTRACTS))
        self.assertEqual("variant", reviewed["GLM-4.6 (Prompt)"]["reason"])
        # The kept variant is a 357B MoE: outside both hosts' review envelope.
        self.assertEqual(
            "outside-envelope", reviewed["GLM-4.6 (FC thinking)"]["reason"]
        )

    def test_fetch_failure_identifies_failing_dependency(self):
        with (
            patch("urllib.request.urlopen", side_effect=OSError("offline")),
            self.assertRaisesRegex(OSError, "https://example.invalid/data: offline"),
        ):
            radar.fetch("https://example.invalid/data")

    def test_oversized_response_reports_named_unavailable_source(self):
        response = MagicMock()
        response.__enter__.return_value = response
        response.headers = {"Content-Type": "application/json"}
        response.read.return_value = b"x" * 17
        url = "https://example.invalid/data"
        with (
            patch.object(radar, "MAX_RESPONSE_BYTES", 16),
            patch.object(radar, "SOURCES", {"swe-bench-verified": url}),
            patch("urllib.request.urlopen", return_value=response),
        ):
            result = radar.collect(CONTRACTS)
        response.read.assert_called_once_with(17)
        self.assertEqual(1, len(result))
        self.assertEqual("swe-bench-verified", result[0]["source"])
        self.assertEqual("unavailable", result[0]["status"])
        self.assertIn(url, result[0]["detail"])
        self.assertIn("exceeds 16-byte limit", result[0]["detail"])

    def test_fetch_accepts_json_at_response_limit(self):
        response = MagicMock()
        response.__enter__.return_value = response
        response.headers = {"Content-Type": "application/json"}
        response.read.return_value = b'{"score": 42}'
        with (
            patch.object(radar, "MAX_RESPONSE_BYTES", len(response.read.return_value)),
            patch("urllib.request.urlopen", return_value=response),
        ):
            result = radar.fetch("https://example.invalid/data")
        self.assertEqual({"score": 42}, result)
        response.read.assert_called_once_with(len(response.read.return_value) + 1)

    def test_http_exception_reports_named_unavailable_source(self):
        url = "https://example.invalid/data"
        response = MagicMock()
        response.__enter__.return_value = response
        response.read.side_effect = http.client.IncompleteRead(b"partial", 10)
        with (
            patch.object(radar, "SOURCES", {"bfcl": url}),
            patch("urllib.request.urlopen", return_value=response),
        ):
            result = radar.collect(CONTRACTS)
        self.assertEqual(1, len(result))
        self.assertEqual(
            ("bfcl", "unavailable"), (result[0]["source"], result[0]["status"])
        )
        self.assertIn(url, result[0]["detail"])
        self.assertIn("IncompleteRead", result[0]["detail"])

    def test_swe_skips_closed_and_multi_model_submissions(self):
        row = SWE_DATA["leaderboards"][0]["results"][0]
        data = {
            "leaderboards": [
                {
                    "name": "Verified",
                    "results": [
                        row | {"os_model": False},
                        row | {"tags": ["Model: qwen", "Model: claude"]},
                    ],
                }
            ]
        }
        self.assertEqual([], radar.swe_leads(data, "https://example.invalid"))

    def test_collection_reports_source_health(self):
        with (
            patch.object(radar, "SOURCES", {"ocrbench-v2": "https://example.invalid"}),
            patch.object(radar, "fetch", return_value="<html>changed</html>"),
        ):
            leads = radar.collect(CONTRACTS)
        self.assertEqual("unsupported", leads[0]["status"])
        self.assertEqual("ocrbench-v2", leads[0]["source"])
        self.assertIn("missing columns", leads[0]["detail"])
        with (
            patch.object(radar, "SOURCES", {"bfcl": "https://example.invalid"}),
            patch.object(radar, "fetch", side_effect=OSError("offline")),
        ):
            leads = radar.collect(CONTRACTS)
        self.assertEqual(
            ("unavailable", "offline"), (leads[0]["status"], leads[0]["detail"])
        )

    def test_each_adapter_rejects_changed_schema(self):
        for name in (
            "livebench",
            "swe-bench-verified",
            "bfcl",
            "ocrbench-v2",
            "olmocr-bench",
        ):
            with (
                self.subTest(source=name),
                patch.object(radar, "SOURCES", {name: "https://example.invalid"}),
                patch.object(radar, "fetch", return_value="changed"),
            ):
                result = radar.collect(CONTRACTS)
                self.assertEqual(
                    (name, "unsupported"), (result[0]["source"], result[0]["status"])
                )
                self.assertTrue(result[0]["detail"])

    def test_source_with_no_eligible_leads_reports_reason(self):
        with (
            patch.object(radar, "SOURCES", {"ocrbench-v2": "https://example.invalid"}),
            patch.object(radar, "fetch", return_value=OCR_CSV.replace("51.4", "41.4")),
        ):
            result = radar.collect(CONTRACTS)
        self.assertEqual("no-shortlist", result[0]["status"])

    def test_shortlist_keeps_top_open_weight_family_per_source_and_role(self):
        leads = [
            {
                "source": "aider-polyglot",
                "family": "Qwen3 32B (diff)",
                "canonicalFamily": "qwen3 32b",
                "publishedScores": {"Aider Polyglot": 60.0},
            },
            {
                "source": "aider-polyglot",
                "family": "Qwen3 32B (chat)",
                "canonicalFamily": "qwen3 32b",
                "publishedScores": {"Aider Polyglot": 55.0},
            },
        ]
        selected = shortlisted(leads)
        self.assertEqual(1, len(selected))
        self.assertEqual("Qwen3 32B (diff)", selected[0]["family"])
        self.assertEqual(
            radar.canonical_family("GLM-4.6 (FC thinking)"),
            radar.canonical_family("GLM-4.6 (Prompt)"),
        )
        self.assertNotEqual(
            radar.canonical_family("DeepSeek R1 (0528)"),
            radar.canonical_family("DeepSeek R1 (0120)"),
        )

    def test_aider_retains_legacy_family_key_and_ledger_identity(self):
        leads = radar.aider_leads(
            [["", "DeepSeek R1 (0528)", "71.4%"], ["", "DeepSeek R1 (0120)", "70.0%"]],
            "aider-polyglot",
            "https://example.invalid/leaderboard",
        )
        self.assertEqual(
            ["deepseek r1", "deepseek r1"], [x["canonicalFamily"] for x in leads]
        )
        reviewed = by_family(radar.review_leads(leads, CONTRACTS))
        self.assertEqual("variant", reviewed["DeepSeek R1 (0120)"]["reason"])
        kept = reviewed["DeepSeek R1 (0528)"]
        self.assertEqual(
            ("outside-envelope", 684), (kept["reason"], kept["size"]["totalParamsB"])
        )
        candidate = kept | {"revision": "v1", "artifact": "Q4.gguf"}
        result = {"host": "terra", "alias": "code", "fingerprint": "abc"}
        marker = "<!-- llm-radar identity=DeepSeek R1 (0528)|v1|Q4.gguf|terra|code fingerprint=abc -->"
        self.assertEqual(marker, radar.issue_marker(candidate, result))
        self.assertTrue(radar.is_duplicate(marker, [{"body": marker}]))

    def test_composite_leaderboard_rows_are_not_self_hosting_candidates(self):
        self.assertFalse(radar.likely_open_weight("DeepSeek R1 + Claude Sonnet"))

    def test_evidence_uses_the_declared_complete_shard_set(self):
        candidate = {
            "family": "Example",
            "revision": "v1",
            "roles": ["coding"],
            "primaryRepo": "org/example",
            "artifactRepo": "org/example-GGUF",
            "artifactFiles": [
                "example-00001-of-00002.gguf",
                "example-00002-of-00002.gguf",
            ],
            "sourceUrl": "https://example.invalid/scores",
            "publishedScores": {"ExampleBench": 99},
        }
        with patch.object(
            radar,
            "fetch_json",
            side_effect=[
                {"num_hidden_layers": 1, "num_key_value_heads": 1, "head_dim": 1},
                [
                    {"type": "file", "path": "example-00001-of-00002.gguf", "size": 4},
                    {"type": "file", "path": "example-00002-of-00002.gguf", "size": 6},
                ],
            ],
        ):
            materialized = radar.materialize_evidence(candidate)
        self.assertEqual(10, materialized["weightBytes"])

    def test_sliding_window_is_not_rejected_by_full_attention_math(self):
        candidate = {
            "config": {
                "num_hidden_layers": 24,
                "num_key_value_heads": 8,
                "head_dim": 128,
                "sliding_window": 128,
            },
            "weightBytes": 12 * 1024**3,
        }
        result = radar.assess(candidate, "terra", "text", TARGET, 15360)
        self.assertEqual("manual-review", result["disposition"])

    def test_moe_is_not_rejected_by_weights_alone(self):
        candidate = {
            "config": {
                "num_hidden_layers": 48,
                "num_key_value_heads": 4,
                "head_dim": 128,
                "num_local_experts": 128,
            },
            "weightBytes": 17 * 1024**3,
        }
        result = radar.assess(candidate, "terra", "code", TARGET, 15360)
        self.assertEqual("manual-review", result["disposition"])

    def test_marker_dedupes_a_replay_but_target_change_reconsiders(self):
        candidate = {"family": "Example", "revision": "v1", "artifact": "Q4.gguf"}
        first = radar.assess(
            {
                "config": {
                    "num_hidden_layers": 1,
                    "num_key_value_heads": 1,
                    "head_dim": 1,
                },
                "weightBytes": 1,
            },
            "terra",
            "text",
            TARGET,
            15360,
        )
        marker = radar.issue_marker(candidate, first)
        self.assertTrue(radar.is_duplicate(marker, [{"body": marker}]))
        changed = radar.assess(
            {
                "config": {
                    "num_hidden_layers": 1,
                    "num_key_value_heads": 1,
                    "head_dim": 1,
                },
                "weightBytes": 1,
            },
            "terra",
            "text",
            TARGET | {"cacheTypeK": "f16"},
            15360,
        )
        self.assertFalse(
            radar.is_duplicate(
                radar.issue_marker(candidate, changed), [{"body": marker}]
            )
        )


class ShortlistPolicyTest(unittest.TestCase):
    """#779: which scored leads earn artifact resolution, and why."""

    def test_incumbent_comparator_suppresses_a_weaker_challenger(self):
        # amos1 `text` is the comparator with declared rows (BFCL); terra
        # `text` shares the role but records an absence, so the same lead
        # meets the source floor there.
        leads = [
            scored("bfcl", "Qwen3-8B (FC)", 42.57),
            scored("bfcl", "Qwen3-8B (Prompt)", 40.43),
            scored("bfcl", "Qwen-Example-Small-8B", 43.0),
            scored("bfcl", "Qwen-Example-8B", 51.0),
        ]
        reviewed = radar.review_leads(leads, CONTRACTS)
        weak = next(x for x in reviewed if x["family"] == "Qwen-Example-Small-8B")
        self.assertEqual("below-threshold+incumbent-suppressed", weak["reason"])
        amos1 = next(a for a in weak["aliases"] if a["host"] == "amos1")
        self.assertEqual("incumbent-suppressed", amos1["verdict"])
        # The best of the incumbent's rows is the bar, plus the margin.
        self.assertEqual(
            (42.57, 43.57), (amos1["comparator"]["score"], amos1["threshold"])
        )
        incumbent = next(
            x
            for x in reviewed
            if x["family"] == "Qwen3-8B (FC)" and x["reason"] != "variant"
        )
        self.assertIn("amos1/text: the incumbent's own row", incumbent["detail"])
        challenger = next(x for x in reviewed if x["family"] == "Qwen-Example-8B")
        self.assertEqual(
            ("shortlisted", ["amos1/text", "terra/text"]),
            (challenger["status"], challenger["challenges"]),
        )

    def test_a_composite_row_cannot_hide_the_open_row_of_its_family(self):
        leads = radar.aider_leads(
            [["", "Qwen3 32B (+ claude)", "70.0%"], ["", "Qwen3 32B", "55.0%"]],
            "aider-polyglot",
            "https://example.invalid/leaderboard",
        )
        reviewed = by_family(radar.review_leads(leads, CONTRACTS))
        self.assertEqual("not-open-weight", reviewed["Qwen3 32B (+ claude)"]["reason"])
        self.assertEqual("shortlisted", reviewed["Qwen3 32B"]["status"])

    def test_source_floor_applies_where_no_comparator_exists(self):
        reviewed = by_family(
            radar.review_leads(
                [
                    scored("aider-polyglot", "Qwen3 32B", 40.0),
                    scored("aider-polyglot", "Qwen Example 14B", 52.0),
                ],
                CONTRACTS,
            )
        )
        below = reviewed["Qwen3 32B"]
        self.assertEqual("below-threshold", below["reason"])
        self.assertIn(
            "no Aider Polyglot row", below["aliases"][0]["comparator"]["note"]
        )
        self.assertEqual("shortlisted", reviewed["Qwen Example 14B"]["status"])

    def test_known_frontier_size_is_outside_the_review_envelope(self):
        reviewed = by_family(
            radar.review_leads(
                [
                    scored("aider-polyglot", "Kimi K2", 59.1),
                    scored("aider-polyglot", "Qwen3 235B A22B", 59.6),
                ],
                CONTRACTS,
            )
        )
        self.assertEqual({"outside-envelope"}, {x["reason"] for x in reviewed.values()})
        self.assertEqual("policy", reviewed["Kimi K2"]["size"]["basis"])
        self.assertEqual("name", reviewed["Qwen3 235B A22B"]["size"]["basis"])

    def test_envelope_is_per_host(self):
        # 27B is inside terra's 60B envelope and amos1's 30B; 32B only terra's.
        lead = scored("livebench", "qwen-example-32b", 70.0)
        result = shortlisted([lead])[0]
        verdicts = {
            f"{a['host']}/{a['alias']}": a["verdict"] for a in result["aliases"]
        }
        self.assertEqual(
            {"terra/text": "eligible", "amos1/text": "outside-envelope"}, verdicts
        )
        self.assertEqual(["terra/text"], result["challenges"])

    def test_unknown_size_is_retained_not_rejected(self):
        result = shortlisted([scored("livebench", "glm-6-unreleased", 70.0)])
        self.assertEqual(1, len(result))
        self.assertEqual("unknown", result[0]["size"]["basis"])
        self.assertIn("parameter count not established", result[0]["reason"])

    def test_api_only_tier_is_excluded_with_its_evidence(self):
        result = radar.review_leads(
            [scored("livebench", "qwen3.7-max", 73.1)], CONTRACTS
        )
        self.assertEqual("no-public-weights", result[0]["reason"])

    def test_cap_reports_the_overflow(self):
        leads = [scored("ocrbench-v2", f"Qwen-VL-{n}B", 60.0 + n) for n in range(1, 8)]
        reviewed = radar.review_leads(leads, CONTRACTS)
        over = [x for x in reviewed if x["reason"] == "over-cap"]
        self.assertEqual(2, len(over))
        self.assertEqual({"Qwen-VL-1B", "Qwen-VL-2B"}, {x["family"] for x in over})

    def test_stale_comparator_falls_back_to_the_floor(self):
        contracts = {
            "terra": {
                "residentBudgetMiB": 15360,
                "targets": {"code": alias_target("coding", "org/new-incumbent:Q4")},
            }
        }
        result = shortlisted(
            [
                scored("swe-bench-verified", "Qwen3-Coder-30B-A3B-Instruct", 60.4),
                scored("swe-bench-verified", "Qwen-Example-Coder-14B", 20.0),
            ],
            contracts,
        )
        # With no trustworthy bar the source floor (10) applies, so both stay.
        self.assertEqual(2, len(result))
        self.assertIn(
            "now serves org/new-incumbent",
            result[0]["aliases"][0]["comparator"]["note"],
        )

    def test_name_size_distinguishes_active_and_expert_counts(self):
        cases = {
            "qwen3.6-27b": 27.0,
            "Qwen3-Coder-480B-A35B-Instruct": 480.0,
            "Kimi-VL-A3-16B": 16.0,
            "Llama-4-Scout-17B-16E-Instruct": None,
            "glm-5.2": None,
        }
        for name, total in cases.items():
            with self.subTest(name=name):
                self.assertEqual(total, radar.name_size(name))

    def test_policy_family_patterns_are_valid_and_cited(self):
        for entry in radar.POLICY["families"]:
            with self.subTest(match=entry["match"]):
                re.compile(entry["match"])
                self.assertTrue(entry["evidence"])
                self.assertTrue(
                    entry.get("totalParamsB") or entry.get("openWeights") is False
                )

    def test_policy_covers_every_fleet_alias(self):
        """Every alias has a comparator or recorded absence for each source of its role.

        The flake check passes the real `myLlamaCpp.evalTargets` exports; a run
        without them checks the fixture contract instead.
        """
        path = os.environ.get("LLM_RADAR_FLEET_TARGETS")
        contracts = json.loads(Path(path).read_text()) if path else CONTRACTS
        self.assertTrue(contracts)
        for host, contract in contracts.items():
            for alias, target in contract["targets"].items():
                entry = radar.POLICY["comparators"].get(host, {}).get(alias)
                with self.subTest(host=host, alias=alias):
                    self.assertIsNotNone(entry, "no comparator policy for this alias")
                    self.assertEqual(target["incumbent"], entry["incumbent"])
                    sources = {
                        s
                        for s, p in radar.SOURCE_POLICIES.items()
                        if p["role"] == target["role"]
                    }
                    self.assertEqual(sources, set(entry["sources"]))
                    for rule in entry["sources"].values():
                        self.assertTrue(
                            rule.get("absent") or (rule["rows"] and rule["note"])
                        )


class FitClassifierTest(unittest.TestCase):
    def assess(self, config, gib, host="terra", alias="text", target=TARGET):
        budget = CONTRACTS[host]["residentBudgetMiB"]
        return radar.assess(
            {"config": config, "weightBytes": int(gib * 1024**3)},
            host,
            alias,
            target,
            budget,
        )

    def test_dense_qwen3_with_a_null_sliding_window_gets_a_standard_estimate(self):
        result = self.assess(
            QWEN3_8B, 4.7, "amos1", target=TARGET | {"contextTokens": 16384}
        )
        # 36 x 8 x 128 x (1 + 1) bytes/token at q8_0.
        self.assertEqual(73728, result["bytesPerToken"])
        self.assertEqual("draft", result["disposition"])
        # Regression: the estimate is compared in bytes, not against MiB.
        self.assertLess(result["estimatedResidentMiB"], 7680)

    def test_standard_kv_estimate_over_budget_is_rejected(self):
        result = self.assess(QWEN3_8B, 4.7, "amos1", target=TARGET)
        self.assertEqual("reject", result["disposition"])
        self.assertIn("standard estimate", result["reason"])

    def test_dense_weights_over_budget_reject_whatever_the_attention(self):
        result = self.assess(QWEN36_27B, 12.65, "amos1")
        self.assertEqual("reject", result["disposition"])
        self.assertIn("dense weights", result["reason"])

    def test_gpt_oss_20b_is_retained_for_review(self):
        result = self.assess(GPT_OSS_20B, 11.3)
        self.assertEqual("manual-review", result["disposition"])

    def test_qwen3_coder_30b_beyond_the_card_is_retained_for_review(self):
        result = self.assess(QWEN3_CODER_30B, 16.5, alias="code")
        self.assertEqual("manual-review", result["disposition"])
        self.assertIn("offload plan", result["reason"])

    def test_hybrid_linear_attention_in_a_nested_config_needs_review(self):
        result = self.assess(QWEN36_27B, 12.65)
        self.assertEqual("manual-review", result["disposition"])
        self.assertIn("hybrid", result["reason"])

    def test_nested_vision_text_config_is_sized(self):
        result = self.assess(
            QWEN3_VL_8B, 4.7, alias="vision", target=TARGET | {"contextTokens": 98304}
        )
        self.assertEqual(73728, result["bytesPerToken"])
        self.assertEqual("draft", result["disposition"])

    def test_latent_attention_and_unfamiliar_types_need_review(self):
        self.assertIn("latent", radar.attention_needs_review(DEEPSEEK_V3))
        self.assertIn(
            "unfamiliar architecture 'newarch'",
            radar.attention_needs_review(QWEN3_8B | {"model_type": "newarch"}),
        )


class EndToEndDryRunTest(unittest.TestCase):
    """A shortlisted lead through evidence, fit, drafting and ledger replay."""

    def run_radar(self, tmp, candidates, ledger=None):
        targets = []
        for host, contract in CONTRACTS.items():
            path = tmp / f"{host}.json"
            path.write_text(json.dumps(contract))
            targets.append(path)
        cand = tmp / "candidates.json"
        cand.write_text(json.dumps(candidates))
        tree = [
            {"type": "file", "path": "Qwen3.6-27B-Q3_K_M.gguf", "size": 13586217184},
            {"type": "file", "path": "Qwen3.6-27B-IQ4_XS.gguf", "size": 15440005344},
        ]

        def fetch_json(url):
            return QWEN36_27B if url.endswith("config.json") else tree

        with patch.object(radar, "fetch_json", side_effect=fetch_json):
            return radar.radar(targets, cand, "unused/repo", True, ledger)

    def candidate(self, artifact="Qwen3.6-27B-Q3_K_M.gguf"):
        lead = shortlisted([scored("livebench", "qwen3.6-27b", 64.03)])[0]
        return lead | {
            "revision": "main",
            "roles": ["generalist"],
            "primaryRepo": "Qwen/Qwen3.6-27B",
            "artifactRepo": "unsloth/Qwen3.6-27B-GGUF",
            "artifactFiles": [artifact],
        }

    def test_replay_makes_no_duplicate_and_a_new_quant_is_reconsidered(self):
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            excluded = radar.review_leads(
                [scored("livebench", "glm-5.2", 73.18)], CONTRACTS
            )
            first = self.run_radar(tmp, [self.candidate(), self.candidate(), *excluded])
            self.assertEqual(
                [("terra", "text", "manual-review")],
                [
                    (
                        d["result"]["host"],
                        d["result"]["alias"],
                        d["result"]["disposition"],
                    )
                    for d in first["drafts"]
                ],
            )
            self.assertEqual(
                [("amos1", "text")],
                [(r["host"], r["alias"]) for r in first["rejected"]],
            )
            # The same lead twice in one run drafts once.
            self.assertEqual(1, len(first["duplicates"]))
            self.assertEqual("outside-envelope", first["excluded"][0]["reason"])

            ledger = tmp / "ledger.json"
            ledger.write_text(
                json.dumps([{"body": d["body"]} for d in first["drafts"]])
            )
            replay = self.run_radar(tmp, [self.candidate()], ledger)
            self.assertEqual([], replay["drafts"])
            self.assertEqual(1, len(replay["duplicates"]))

            # IQ4_XS: 14.4 GiB of dense weights + 1 GiB reserve > terra's 15 GiB.
            requant = self.run_radar(
                tmp, [self.candidate("Qwen3.6-27B-IQ4_XS.gguf")], ledger
            )
            self.assertEqual([], requant["drafts"])
            self.assertEqual(
                {"terra", "amos1"}, {r["host"] for r in requant["rejected"]}
            )


if __name__ == "__main__":
    unittest.main()
