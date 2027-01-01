# Offline unit tests for the HortusFox task notifier dedupe planning.
_: {
  perSystem =
    { pkgs, ... }:
    {
      checks.hortusfox-task-notify =
        pkgs.runCommand "hortusfox-task-notify-tests"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            cp ${../apps/_hortusfox/task-notify.py} task-notify.py
            cp ${../apps/_hortusfox/task-notify-test.py} task-notify-test.py
            python3 task-notify-test.py
            touch "$out"
          '';
    };
}
