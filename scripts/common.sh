# Helpers shared by scripts/bootstrap.sh and scripts/destroy.sh.
# Sourced, not executed. Expects AWS_REGION and the repository root as cwd.

REPO_SLUG=coperman12/devops-final-project

# Value of an SSM parameter, empty when it does not exist.
param() {
  aws ssm get-parameter --name "$1" --with-decryption \
    --query Parameter.Value --output text 2>/dev/null || true
}

# Stores a SecureString. The value goes through a private temp file, never
# the command line.
put_secret() { # name value
  local tmp; tmp=$(mktemp); chmod 600 "$tmp"
  NAME="$1" VALUE="$2" python3 -c 'import json, os
print(json.dumps({"Name": os.environ["NAME"], "Type": "SecureString",
                  "Value": os.environ["VALUE"], "Overwrite": True}))' > "$tmp"
  aws ssm put-parameter --cli-input-json "file://$tmp" > /dev/null
  rm -f "$tmp"
}

tf_out() { terraform -chdir=terraform/bootstrap output -raw "$1" 2>/dev/null; }

# --- Jenkins REST API (admin user, password from SSM) -----------------------

jenkins_init() { # url password
  JENKINS_URL=${1%/}
  JENKINS_PASSWORD=$2
  JENKINS_COOKIES=$(mktemp)
  trap 'rm -f "$JENKINS_COOKIES"' EXIT
}

jenkins_get() { # path
  curl -sf -u "admin:$JENKINS_PASSWORD" -b "$JENKINS_COOKIES" "$JENKINS_URL$1"
}

# True when Jenkins answers and the job exists (JCasC has loaded).
jenkins_job_ready() { # job
  jenkins_get "/job/$1/api/json" > /dev/null 2>&1
}

wait_for_job() { # job timeout_seconds
  local deadline=$((SECONDS + $2))
  until jenkins_job_ready "$1"; do
    if [ $SECONDS -ge $deadline ]; then return 1; fi
    sleep 10
  done
}

# Starts a build and prints its number.
jenkins_build() { # job query-string
  local next crumb
  next=$(jenkins_get "/job/$1/api/json?tree=nextBuildNumber" |
    python3 -c 'import sys, json; print(json.load(sys.stdin)["nextBuildNumber"])')
  crumb=$(curl -sf -u "admin:$JENKINS_PASSWORD" -c "$JENKINS_COOKIES" "$JENKINS_URL/crumbIssuer/api/json" |
    python3 -c 'import sys, json; d = json.load(sys.stdin); print(d["crumbRequestField"] + ":" + d["crumb"])')
  curl -sf -o /dev/null -u "admin:$JENKINS_PASSWORD" -b "$JENKINS_COOKIES" -H "$crumb" \
    -X POST "$JENKINS_URL/job/$1/buildWithParameters?$2"
  echo "$next"
}

# Waits for a build to finish and prints its result (SUCCESS, FAILURE, ...).
wait_for_build() { # job number timeout_seconds
  local deadline=$((SECONDS + $3)) state
  while [ $SECONDS -lt $deadline ]; do
    state=$(jenkins_get "/job/$1/$2/api/json?tree=building,result" 2>/dev/null |
      python3 -c 'import sys, json; d = json.load(sys.stdin); print("" if d["building"] else d["result"])' 2>/dev/null || true)
    if [ -n "$state" ]; then echo "$state"; return 0; fi
    sleep 15
  done
  echo TIMEOUT
}

# --- GitHub push webhook ------------------------------------------------------

# Makes <hook_url> the only Jenkins webhook of the repository: hooks of
# earlier Jenkins servers (other addresses) are removed. GITHUB_TOKEN and
# GITHUB_WEBHOOK_SECRET come from the environment.
github_webhook() { # create|delete hook_url
  ACTION=$1 HOOK_URL=$2 REPO=$REPO_SLUG python3 - <<'PY'
import json, os, urllib.request

api = f"https://api.github.com/repos/{os.environ['REPO']}/hooks"
headers = {"Authorization": f"Bearer {os.environ['GITHUB_TOKEN']}",
           "Accept": "application/vnd.github+json"}

def call(method, url, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    with urllib.request.urlopen(req) as res:
        text = res.read()
        return json.loads(text) if text else None

wanted = os.environ["HOOK_URL"]
for hook in call("GET", api):
    url = hook.get("config", {}).get("url", "")
    if url.endswith("/github-webhook/") and (url != wanted or os.environ["ACTION"] == "delete"):
        call("DELETE", f"{api}/{hook['id']}")
        print(f"    removed webhook {url}")

if os.environ["ACTION"] == "create":
    config = {"url": wanted, "content_type": "json", "insecure_ssl": "0",
              "secret": os.environ["GITHUB_WEBHOOK_SECRET"]}
    existing = [h for h in call("GET", api) if h.get("config", {}).get("url") == wanted]
    if existing:
        call("PATCH", f"{api}/{existing[0]['id']}", {"config": config, "events": ["push"], "active": True})
        print(f"    updated webhook {wanted}")
    else:
        call("POST", api, {"name": "web", "config": config, "events": ["push"], "active": True})
        print(f"    created webhook {wanted}")
PY
}
