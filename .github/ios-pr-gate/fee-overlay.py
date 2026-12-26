import json
import os
from pathlib import Path


source = Path("Bitkit/Constants/Env.swift").resolve()
temp = Path(os.environ["RUNNER_TEMP"])
overlay = temp / "Env.swift"
original = source.read_text()
anchor = '        default: "https://rates.staging.bitkit.to/api"'
if original.count(anchor) != 1:
    raise RuntimeError("Review the E2E fee endpoint against Env.blocktankClientServer")
overlay.write_text(original.replace(anchor, '''        case .regtest where isE2E && launchArgumentValue("E2E_BOOST_FEES") == "1":
            "http://127.0.0.1:23080/api"
''' + anchor))
(temp / "boost-vfs.json").write_text(json.dumps({
    "version": 0,
    "use-external-names": False,
    "roots": [{"type": "file", "name": str(source), "external-contents": str(overlay)}],
}))
