import os
import re
import json
import getpass
import subprocess
from typesafe_sdk import TypeSafeClient, Choice, Noul

USER = re.escape(getpass.getuser())

def get_api_key():
    """Env first, then whichever secret store this machine has."""
    key = os.environ.get("TYPESAFE_API_KEY", "").strip()
    if key:
        return key
    for cmd in (["pass", "show", "typesafe/api-key"],
                ["op", "read", "op://Private/Typesafe/api-key"]):
        try:
            out = subprocess.check_output(cmd, stderr=subprocess.DEVNULL)
        except Exception:
            continue
        value = out.decode().strip()
        if value:
            return value
    raise RuntimeError(
        "no typesafe api-key: set TYPESAFE_API_KEY, or store it in pass or 1Password")

def run_cmd(cmd):
    res = subprocess.run(cmd, capture_output=True, text=True)
    return res.stdout.strip()

def sanitize_slug(text):
    text = text.lower().strip()
    text = re.sub(r'[^a-z0-9_-]+', '-', text)
    return text.strip('-')[:30]

def extract_candidates_for_window(session_label, window_label, capture_text):
    candidates = {} # slug -> description
    lower = capture_text.lower()
    
    # 1. Idle or interactive shell
    if "last login:" in lower or re.search(r'\[i\]\s+' + USER + r'@.*>\s*$', lower):
        candidates["terminal-shell"] = "An interactive shell prompt waiting for user commands"
        candidates["rex-config-shell"] = "Shell window in ~/.config/rex for Rex multiplexer settings"

    # 2. Agent sessions
    is_agent = "tokens:" in lower or "bypass permissions" in lower or "sessionstart:" in lower or "✻" in lower or "pi update" in lower or "(mistral)" in lower
    if is_agent:
        if "pi update" in lower or "pi-subagents" in lower or "zai-glm" in lower:
            candidates["pi-fleet-agent"] = "Pi coding agent running GLM on powerhive fleet trial"
        if "route 53" in lower or "staging.powerhive.com" in lower or "hetzner" in lower:
            candidates["staging-dns-route53"] = "Agent configuring staging DNS, Route 53 and subzones"
        if "dockerfile" in lower or "grid-backend" in lower or "financier-app" in lower:
            candidates["staging-docker-containers"] = "Agent auditing backend container status and Docker builds"
        if "powerhive" in lower or "policy" in session_label:
            candidates["policy-generator-agent"] = "Coding agent developing Powerhive policy generator and deployment config"
            candidates["powerhive-dev"] = "General Powerhive developer agent session"
        if "mock-zanifu" in lower or "zanifu.rs" in lower:
            candidates["mock-zanifu-agent"] = "Agent working on mock-zanifu server and payment scenarios"
        if "acp" in lower or "sandbox seat" in lower:
            candidates["openrig-acp-worker"] = "Agent analyzing OpenRig ACP (Agent Client Protocol) and sandbox seats"
        if "flow-digest" in lower or "dagu mounts" in lower or ("jev" in lower and "openrig" in session_label):
            candidates["dagu-jev-sandbox-agent"] = "Agent architecting Dagu security flow and Jev sandboxing"
        if "opus" in lower or "rwa-token" in session_label:
            candidates["rwa-token-editor"] = "Agent refining and shortening RWA token economics model"
        if "rename_with_jev" in lower or "proceed take my jve api" in lower:
            candidates["renamer-agent"] = "Active Antigravity assistant executing Rex window rename via Jev"

    # 3. Cockpit or layout control
    if "cockpit" in lower or "init.lua" in lower or window_label in ["control", "rex-cockpit"]:
        candidates["rex-cockpit"] = "Multiplexer cockpit layout and multi-pane launcher configuration"

    # 4. Background jobs / monitoring
    if "watching gha" in lower or "flue-workflows" in lower:
        candidates["gha-workflow-monitor"] = "Live monitoring of GitHub Actions workflow deployment"
        candidates["flue-workflows-mac"] = "Mac worker terminal for ai-flue-workflows"

    # 5. Finance
    if "finance" in session_label or "ibkr" in lower:
        candidates["finance-ibkr"] = "Finance workspace for IBKR integration, trading and reports"

    # 6. Fallbacks only if candidates too few
    if len(candidates) < 2:
        candidates[f"{session_label}-main"] = f"Primary workspace for session {session_label}"
        candidates[f"{session_label}-shell"] = f"Interactive shell for {session_label}"

    return candidates

def main():
    api_key = get_api_key()
    client = TypeSafeClient(api_key=api_key)
    print("TypeSafe Client initialized successfully (using key from pass).")
    
    # List sessions
    sess_json = run_cmd(["rex", "session", "ls", "--json"])
    sessions = json.loads(sess_json).get("sessions", [])
    
    results = []

    for s in sessions:
        s_id = s["session_id"]
        s_label = s["label"]
        print(f"\nProcessing Session: {s_label} ({s_id})")
        
        # Check if session needs renaming (e.g. spaces like 'fixed flow')
        if " " in s_label:
            new_s_label = sanitize_slug(s_label)
            print(f"  Renaming session '{s_label}' -> '{new_s_label}'")
            run_cmd(["rex", "session", "rename", s_id, new_s_label])
            s_label = new_s_label

        # Get windows
        win_json = run_cmd(["rex", "window", "ls", "-s", s_id, "--json"])
        try:
            windows = json.loads(win_json).get("windows", [])
        except Exception:
            continue
            
        for w in windows:
            w_id = w["window_id"]
            w_label = w["label"]
            
            # Capture scrollback
            cap_text = run_cmd(["rex", "capture", "-s", s_id, "-w", w_id, "--trim"])
            if not cap_text:
                continue
                
            candidates_map = extract_candidates_for_window(s_label, w_label, cap_text)
            criteria = dict(candidates_map)
            criteria["none"] = "None of the candidate labels accurately matches this window"
            
            # Use last 1200 characters for concise prompt state
            state_text = f"Rex Session: {s_label}\nCurrent Window Label: {w_label}\n\nTerminal Scrollback:\n{cap_text[-1200:]}"
            
            try:
                resp = client.system_one(
                    state=state_text,
                    questions={
                        "chosen_name": Choice(
                            instructions="Which candidate name best identifies what this terminal window is doing?",
                            criteria=criteria
                        ),
                        "is_accurate": Noul(
                            instructions="Does the chosen label accurately reflect the terminal's active purpose or content?"
                        )
                    },
                    model="jev-latest"
                )
                
                chosen = resp.answers["chosen_name"].choice
                conf = resp.answers["chosen_name"].confidence
                prob_acc = resp.answers["is_accurate"].noul
                
                print(f"  Window '{w_label}' [{w_id[-8:]}]:")
                print(f"    Candidates : {list(candidates_map.keys())}")
                print(f"    Jev Pick   : {chosen} (conf: {conf:.2f}, accuracy: {prob_acc:.2f})")
                
                if chosen != "none" and (conf >= 0.4 or prob_acc >= 0.5):
                    # Perform rename
                    run_cmd(["rex", "window", "rename", "-s", s_id, w_id, chosen])
                    print(f"    -> Renamed to '{chosen}'")
                    results.append({"session": s_label, "old": w_label, "new": chosen, "conf": conf})
                else:
                    print("    -> Skipped (low confidence or 'none')")
                    
            except Exception as e:
                print(f"    Jev API error: {e}")

    print("\n================ SUMMARY ================")
    for r in results:
        print(f"[{r['session']}] {r['old']} -> {r['new']} (conf: {r['conf']:.2f})")

if __name__ == "__main__":
    main()
