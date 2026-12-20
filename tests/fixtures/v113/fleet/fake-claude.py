"""Fake claude: records argv and cwd to TF_FAKE_LOG."""
import os, sys
with open(os.environ["TF_FAKE_LOG"], "a") as f:
    f.write("claude cwd=%s argv=%s\n" % (os.getcwd(), sys.argv[1:]))
