_: {
  perSystem =
    { pkgs, ... }:
    {
      checks = {
        # Keep-set, live-model and freed-space guards of
        # `task llm:models:prune`, against a fake router and model cache.
        # The script runs on the serving host with GNU tools; provide the
        # same here so a Darwin build of the check exercises them too.
        llm-prune-models =
          pkgs.runCommand "llm-prune-models-tests"
            {
              nativeBuildInputs = with pkgs; [
                python3
                bash
                coreutils
                findutils
                gnugrep
                gnused
                curl
                jq
              ];
              __darwinAllowLocalNetworking = true;
            }
            ''
              export LLM_PRUNE_SCRIPT=${../../scripts/llm-prune-models.sh}
              export LLM_API_KEY_SCRIPT=${../../scripts/llm-api-key.sh}
              python3 ${../../scripts/llm-prune-models-test.py}
              touch "$out"
            '';

        # The API key reader every `task llm:*` credential read goes
        # through: each published key format, and that the key reaches
        # neither argv nor stderr, against fake sudo, ssh and flake reads.
        llm-api-key =
          pkgs.runCommand "llm-api-key-tests"
            {
              nativeBuildInputs = with pkgs; [
                python3
                bash
                coreutils
                gnused
              ];
            }
            ''
              export LLM_API_KEY_SCRIPT=${../../scripts/llm-api-key.sh}
              python3 ${../../scripts/llm-api-key-test.py}
              touch "$out"
            '';

        # Scorer and gate checks for `task llm:eval` / `task llm:gate`
        # (#555). Synthetic cases only; the real fixtures are private and
        # never enter the store.
        llm-eval =
          pkgs.runCommand "llm-eval-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
            }
            ''
              cp ${../../scripts/llm-eval.py} llm-eval.py
              cp ${../../scripts/llm_router.py} llm_router.py
              cp ${../../scripts/llm-eval-test.py} llm-eval-test.py
              python3 llm-eval-test.py
              touch "$out"
            '';

        # Calibration, timings, /v1/vram, /proc accounting and memory-pressure
        # checks for `task llm:bench` (#853), against a fake server and a
        # fake /proc.
        llm-bench =
          pkgs.runCommand "llm-bench-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
              __darwinAllowLocalNetworking = true;
            }
            ''
              cp ${../../scripts/llm-bench.py} llm-bench.py
              cp ${../../scripts/llm-bench-test.py} llm-bench-test.py
              python3 llm-bench-test.py
              touch "$out"
            '';

        # Matrix, resume, timeout, isolation, sandbox and report checks for
        # `task llm:agent-eval` (#613, #1190, #1189), against a fake pi, a
        # fake opencode, a fake `sandbox` launcher and synthetic tasks.
        llm-agent-eval =
          pkgs.runCommand "llm-agent-eval-tests"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.git
                pkgs.gnutar
              ];
            }
            ''
              export HOME=$TMPDIR
              cp ${../../scripts/llm-agent-eval.py} llm-agent-eval.py
              cp ${../../scripts/llm_router.py} llm_router.py
              cp ${../../scripts/llm-agent-eval-test.py} llm-agent-eval-test.py
              cp ${../../scripts/llm-agent-eval-guest.sh} llm-agent-eval-guest.sh
              python3 llm-agent-eval-test.py
              touch "$out"
            '';

        # Blinding, swapped-order consistency, review resume/refusal and
        # report checks for `task llm:pairwise` (#614), against a fake
        # router and synthetic cases.
        llm-pairwise-eval =
          pkgs.runCommand "llm-pairwise-eval-tests"
            {
              nativeBuildInputs = [ pkgs.python3 ];
            }
            ''
              cp ${../../scripts/llm-pairwise-eval.py} llm-pairwise-eval.py
              cp ${../../scripts/llm_router.py} llm_router.py
              cp ${../../scripts/llm-pairwise-eval-test.py} llm-pairwise-eval-test.py
              python3 llm-pairwise-eval-test.py
              touch "$out"
            '';
      };
    };
}
