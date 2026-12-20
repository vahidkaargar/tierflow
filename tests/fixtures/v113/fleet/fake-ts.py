"""Fake tailscale: `status --json` prints the fixture."""
import os, sys
sys.stdout.write(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "tailscale.json")).read())
