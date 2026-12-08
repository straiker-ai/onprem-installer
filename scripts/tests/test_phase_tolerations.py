"""Guard for the phase order of scripts/install-straiker.sh.

Phases listed before "straiker-system" run before Karpenter has any NodePool (straiker-system creates them), so on a fresh cluster the
only nodes are the system nodes, which carry the CriticalAddonsOnly taint. A Helm chart installed in such a phase must tolerate that
taint, or its pods stay Pending until Helm's --wait times out ("context deadline exceeded"). This happened with alb-controller after
edge-infra and alb-controller were moved ahead of straiker-system (found by the first end-to-end install of rc7).

Run:  python3 scripts/tests/test_phase_tolerations.py
      STRAIKER_INSTALLER=/path/to/install-straiker.sh python3 scripts/tests/test_phase_tolerations.py   (another copy)
"""
import os
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALLER = Path(os.environ.get("STRAIKER_INSTALLER", ROOT / "scripts" / "install-straiker.sh"))
SRC = INSTALLER.read_text()

# Phases that install a chart before straiker-system without a toleration in the installer, and why that is fine.
ALLOWED = {
    "karpenter": "the upstream Karpenter chart tolerates CriticalAddonsOnly by default",
    "artifacts_sync": "the straiker-artifact chart's template helper adds the toleration (checked in test_artifact_chart_tolerates)",
}


def all_phases():
    m = re.search(r"^declare -a ALL_PHASES=\((.*?)\)\s*$", SRC, re.M)
    assert m, "ALL_PHASES not found"
    return re.findall(r'"([a-z0-9-]+)"', m.group(1))


def function_body(name):
    m = re.search(r"^" + re.escape(name) + r"\(\) \{\n(.*?)^\}", SRC, re.M | re.S)
    return m.group(1) if m else None


class PhasesBeforeStraikerSystem(unittest.TestCase):
    def test_phase_list_is_parsed(self):
        phases = all_phases()
        self.assertIn("straiker-system", phases)
        self.assertGreater(phases.index("straiker-system"), 5, phases)

    def test_helm_installs_tolerate_the_system_node_taint(self):
        phases = all_phases()
        before = phases[: phases.index("straiker-system")]
        missing = []
        checked = 0
        for phase in before:
            fn = "phase_" + phase.replace("-", "_")
            body = function_body(fn)
            if body is None or not re.search(r"helm (upgrade --install|install)\b", body):
                continue
            checked += 1
            key = phase.replace("-", "_")
            if "CriticalAddonsOnly" not in body and key not in ALLOWED:
                missing.append(phase)
        self.assertGreater(checked, 0, "no Helm install found before straiker-system: the parser is broken")
        self.assertEqual(
            missing,
            [],
            "these phases install a Helm chart before straiker-system (before Karpenter has any NodePool) without a "
            "CriticalAddonsOnly toleration: their pods stay Pending on a fresh cluster; add the toleration or list the phase in ALLOWED "
            "with the reason: %s" % missing,
        )

    def test_artifact_chart_tolerates(self):
        helper = (ROOT / "charts" / "straiker-artifact" / "templates" / "_helpers.tpl").read_text()
        self.assertIn("CriticalAddonsOnly", helper)


if __name__ == "__main__":
    unittest.main()
