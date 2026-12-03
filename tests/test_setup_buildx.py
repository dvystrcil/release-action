"""setup-buildx: the fleet's one buildkitd.toml (homelab#2764).

Stdlib only (tomllib), so the `deploy` job's bare python3 runs it.
"""
import os
import re
import tomllib
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ACTION = os.path.join(ROOT, "setup-buildx", "action.yaml")
TOML = os.path.join(ROOT, "setup-buildx", "buildkitd.toml")


class BuildkitdConfig(unittest.TestCase):
    def setUp(self):
        with open(TOML, "rb") as f:
            self.cfg = tomllib.load(f)

    def test_docker_hub_pulls_go_through_harbor_proxy_cache(self):
        # Path-prefixed form: buildkit joins /v2 + the path, so this
        # resolves to https://harbor.sirddail.net/v2/dockerhub-proxy/...
        self.assertEqual(
            self.cfg["registry"]["docker.io"]["mirrors"],
            ["harbor.sirddail.net/dockerhub-proxy"],
        )

    def test_harbor_core_push_target_trusts_system_cas(self):
        # The stanza the 57 copy-pasted blocks carry today.
        self.assertEqual(
            self.cfg["registry"]["harbor-core.harbor.svc.cluster.local"]["ca"],
            ["/etc/ssl/certs/ca-certificates.crt"],
        )

    def test_mirror_has_no_scheme(self):
        # buildkit adds https:// itself; a scheme here is a different host.
        for m in self.cfg["registry"]["docker.io"]["mirrors"]:
            self.assertNotRegex(m, r"^[a-z]+://")


class Action(unittest.TestCase):
    def setUp(self):
        with open(ACTION) as f:
            self.text = f.read()

    def test_passes_the_shipped_toml(self):
        self.assertIn(
            "buildkitd-config: ${{ github.action_path }}/buildkitd.toml",
            self.text,
        )

    def test_third_party_action_is_sha_pinned(self):
        code = "\n".join(l for l in self.text.splitlines()
                         if not l.lstrip().startswith("#"))
        uses = re.findall(r"uses:\s*(\S+)", code)
        self.assertTrue(uses)
        for u in uses:
            self.assertRegex(u, r"^docker/setup-buildx-action@[0-9a-f]{40}$")


if __name__ == "__main__":
    unittest.main()
