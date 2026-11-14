#!/usr/bin/env bash
# Switches existing Arma Reforger instances from the CubeCoders "Arma Reforger"
# template to "Arma Reforger (Split IPs)" from zJanny/AMPTemplates, and makes
# sure the switch survives AMP upgrades.
#
# Why two places have to change:
#   1. The instance itself: GenericModule.kvp, configmanifest.json,
#      metaconfig.json and arma-reforger/AMP_serverconfig.json.
#   2. ADS's record of the instance in ~/.ampdata/instances.json. Its
#      "DeploymentArgs" hold a snapshot of the template the instance was created
#      from (every template key as "GenericModule.<key>"). AMP re-applies that
#      snapshot to GenericModule.kvp on upgrade / reactivation, so if only (1) is
#      changed the instance silently falls back to the old template.
#   ADS is stopped while instances.json is edited, otherwise it overwrites it.
#   Game instances keep running while ADS is down; only the selected ones are
#   stopped (and started again afterwards if they were running).
#
# Usage (run as the user that owns the AMP datastore, usually "amp"):
#   ./install-reforger-splitip.sh                      # prompts for instance names
#   ./install-reforger-splitip.sh Server01 Server02    # instance names as arguments
#   ./install-reforger-splitip.sh all                  # every Arma Reforger instance
#
# Environment overrides:
#   AMP_DATASTORE   instances directory (default: ~/.ampdata/instances)
#   ADS_INSTANCE    ADS instance name   (default: autodetected)
#   ASSUME_YES=1    don't ask for confirmation

set -euo pipefail

REPO_OWNER="zJanny"
REPO_NAME="AMPTemplates"
REPO_BRANCH="main"
REPO_ENTRY="${REPO_OWNER}/${REPO_NAME}:${REPO_BRANCH}"
REPO_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}.git"
SOURCE_NAME="${REPO_OWNER}-${REPO_NAME}-${REPO_BRANCH}"
TEMPLATE_ROOT="arma-reforger"

DATASTORE="${AMP_DATASTORE:-$HOME/.ampdata/instances}"
INSTANCES_JSON="$(dirname "$DATASTORE")/instances.json"
STAMP="$(date +%Y%m%d-%H%M%S)"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

command -v ampinstmgr >/dev/null || die "ampinstmgr not found. Is AMP installed?"
command -v python3    >/dev/null || die "python3 is required."
command -v git        >/dev/null || die "git is required."
[ -d "$DATASTORE" ]      || die "AMP datastore not found at $DATASTORE (set AMP_DATASTORE)."
[ -f "$INSTANCES_JSON" ] || die "ADS instance list not found at $INSTANCES_JSON."

owner="$(stat -c %U "$DATASTORE")"
[ "$(id -un)" = "$owner" ] || die "Run this as '$owner' (owner of $DATASTORE), e.g.: sudo -u $owner $0 $*"

# Prints "Yes" or "No" for the instance's Running state.
is_running() {
    ampinstmgr -l 2>/dev/null | awk -v name="$1" '
        /Instance Name/ { found = ($NF == name) }
        found && /Running/ { print $NF; exit }'
}

# ------------------------------------------------------------ Find ADS --

if [ -n "${ADS_INSTANCE:-}" ]; then
    ADS_DIR="$DATASTORE/$ADS_INSTANCE"
else
    ADS_DIR="$(dirname "$(ls "$DATASTORE"/*/ADSModule.kvp 2>/dev/null | head -1)")"
fi
[ -f "$ADS_DIR/ADSModule.kvp" ] || die "Could not find the ADS instance (set ADS_INSTANCE)."
ADS_NAME="$(basename "$ADS_DIR")"
ADS_KVP="$ADS_DIR/ADSModule.kvp"
SOURCE_DIR="$ADS_DIR/Plugins/ADSModule/DeploymentTemplates/$SOURCE_NAME"

info "Using ADS instance $ADS_NAME"

# ----------------------------------------------- Fetch template source --

# ADS fetches configured repositories itself; make sure our copy is present and current.
if [ -d "$SOURCE_DIR/.git" ]; then
    info "Updating template source $SOURCE_NAME"
    git -C "$SOURCE_DIR" fetch -q origin "$REPO_BRANCH"
    git -C "$SOURCE_DIR" reset -q --hard "origin/$REPO_BRANCH"
else
    info "Fetching template source $SOURCE_NAME"
    mkdir -p "$(dirname "$SOURCE_DIR")"
    git clone -q --branch "$REPO_BRANCH" "$REPO_URL" "$SOURCE_DIR"
fi
[ -f "$SOURCE_DIR/$TEMPLATE_ROOT.kvp" ] || die "$TEMPLATE_ROOT.kvp not found in $SOURCE_DIR"
TEMPLATE_NAME="$(grep -m1 '^Meta.DisplayName=' "$SOURCE_DIR/$TEMPLATE_ROOT.kvp" | cut -d= -f2-)"

# ------------------------------------------------------ Pick instances --

mapfile -t candidates < <(grep -l "^Meta.ConfigRoot=$TEMPLATE_ROOT.kvp" "$DATASTORE"/*/GenericModule.kvp 2>/dev/null | xargs -r -n1 dirname | xargs -r -n1 basename)
[ ${#candidates[@]} -gt 0 ] || die "No Arma Reforger instances found in $DATASTORE."

instances=("$@")
if [ ${#instances[@]} -eq 0 ]; then
    echo
    echo "Arma Reforger instances on this machine:"
    for c in "${candidates[@]}"; do
        printf "  %-22s %s\n" "$c" "$(grep -h '^Meta.DisplayName=' "$DATASTORE/$c/GenericModule.kvp" | cut -d= -f2-)  ($(grep -h '^Meta.OriginalSource=' "$DATASTORE/$c/GenericModule.kvp" | cut -d= -f2-))"
    done
    echo
    read -r -p "Instance name(s) to switch (space or comma separated, 'all' for every one): " answer
    read -r -a instances <<< "${answer//,/ }"
fi
if [ "${instances[*]:-}" = "all" ]; then
    instances=("${candidates[@]}")
fi
[ ${#instances[@]} -gt 0 ] || die "No instances given."

for name in "${instances[@]}"; do
    kvp="$DATASTORE/$name/GenericModule.kvp"
    [ -f "$kvp" ] || die "'$name' is not a generic (template-based) instance in $DATASTORE."
    grep -q "^Meta.ConfigRoot=$TEMPLATE_ROOT.kvp" "$kvp" || die "'$name' is not an Arma Reforger instance."
done

echo
echo "These instances will be switched to \"$TEMPLATE_NAME\" ($SOURCE_NAME):"
printf "  %s\n" "${instances[@]}"
echo "They are stopped while their files are changed and started again if they were running."
echo "ADS ($ADS_NAME) is stopped briefly to update $INSTANCES_JSON; other game servers keep running."
if [ "${ASSUME_YES:-0}" != "1" ]; then
    read -r -p "Continue? [y/N] " ok
    [[ "$ok" =~ ^[Yy] ]] || die "Aborted."
fi

# ---------------------------------------------------- Stop everything --

running=()
ads_stopped=0

restart_all() {
    if [ "$ads_stopped" = "1" ]; then
        info "Starting $ADS_NAME"
        ampinstmgr --StartInstance "$ADS_NAME" >/dev/null || echo "WARNING: could not start $ADS_NAME" >&2
        ads_stopped=0
    fi
    for name in "${running[@]}"; do
        info "Starting $name"
        ampinstmgr --StartInstance "$name" >/dev/null || echo "WARNING: could not start $name" >&2
    done
    running=()
}

on_error() {
    echo >&2
    echo "ERROR: something went wrong, see above. Restarting what was stopped." >&2
    echo "Backups: $INSTANCES_JSON.bak-$STAMP, $ADS_KVP.bak-$STAMP and <instance>/template-backup-$STAMP/" >&2
    restart_all
}
trap on_error ERR

for name in "${instances[@]}"; do
    if [ "$(is_running "$name")" = "Yes" ]; then
        info "Stopping $name"
        ampinstmgr --StopInstance "$name" >/dev/null
        running+=("$name")
    fi
done

info "Stopping $ADS_NAME"
ampinstmgr --StopInstance "$ADS_NAME" >/dev/null
ads_stopped=1

# --------------------------------------------------------------- Backup --

cp -p "$INSTANCES_JSON" "$INSTANCES_JSON.bak-$STAMP"
cp -p "$ADS_KVP" "$ADS_KVP.bak-$STAMP"
for name in "${instances[@]}"; do
    dir="$DATASTORE/$name"
    backup="$dir/template-backup-$STAMP"
    mkdir -p "$backup"
    for f in GenericModule.kvp configmanifest.json metaconfig.json "$TEMPLATE_ROOT/AMP_serverconfig.json"; do
        if [ -f "$dir/$f" ]; then cp -p "$dir/$f" "$backup/$(basename "$f")"; fi
    done
done
info "Backups written (suffix $STAMP)"

# -------------------------------------------------------- Apply changes --

python3 - "$DATASTORE" "$INSTANCES_JSON" "$ADS_KVP" "$SOURCE_DIR" "$TEMPLATE_ROOT" "$SOURCE_NAME" "$REPO_ENTRY" "$REPO_OWNER/$REPO_NAME" "${instances[@]}" <<'PY'
import json, os, re, shutil, sys

datastore, instances_json, ads_kvp, src, root, source_name, repo_entry, repo_slug, *names = sys.argv[1:]

def read_kvp(path):
    out = {}
    for line in open(path, encoding="utf-8-sig").read().splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            out[k] = v
    return out

def write_kvp_updates(path, updates):
    lines = open(path, encoding="utf-8-sig").read().splitlines()
    seen = set()
    for i, line in enumerate(lines):
        k = line.split("=", 1)[0]
        if k in updates:
            lines[i] = f"{k}={updates[k]}"
            seen.add(k)
    lines += [f"{k}={v}" for k, v in updates.items() if k not in seen]
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")

def compact(obj):
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False)

def resolve(value):
    """Inline @IncludeJson[file] references the way ADS does when deploying."""
    m = re.fullmatch(r"@IncludeJson\[(.+)\]", value)
    if not m:
        return value
    with open(os.path.join(src, m.group(1)), encoding="utf-8-sig") as f:
        return compact(json.load(f))

def with_ports_of(template_ports, current_ports_json):
    """Template port definitions, but keep the port numbers this instance already uses."""
    try:
        current = {p["Ref"]: p["Port"] for p in json.loads(current_ports_json or "[]")}
    except (ValueError, KeyError, TypeError):
        current = {}
    ports = json.loads(template_ports)
    for p in ports:
        if p.get("Ref") in current:
            p["Port"] = current[p["Ref"]]
    return compact(ports)

tmpl = read_kvp(os.path.join(src, root + ".kvp"))
upstream_path = os.path.join(os.path.dirname(src), "CubeCoders-AMPTemplates-main", root + ".kvp")
upstream = read_kvp(upstream_path) if os.path.exists(upstream_path) else {}
tmpl_ports = resolve(tmpl["App.Ports"])

# ---- 1. ADS repository list --------------------------------------------------

lines = open(ads_kvp, encoding="utf-8-sig").read().splitlines()
key = "ADS.ConfigurationRepositories="
idx = next((i for i, l in enumerate(lines) if l.startswith(key)), None)
repos = json.loads(lines[idx][len(key):]) if idx is not None else ["CubeCoders/AMPTemplates:main"]
new_repos = [r for r in repos if repo_slug.lower() not in r.lower()] + [repo_entry]
if new_repos != repos:
    line = key + compact(new_repos)
    if idx is None:
        lines.append(line)
    else:
        lines[idx] = line
    with open(ads_kvp, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    print(f"    ADS repositories: {line}")

# ---- 2. Instance files ------------------------------------------------------

# Values the user sets per instance; the template only provides defaults for them.
KEEP_INSTANCE = {"App.MaxUsers", "App.RemoteAdminPassword", "App.ApplicationIPBinding"}

for name in names:
    inst_dir = os.path.join(datastore, name)
    kvp_path = os.path.join(inst_dir, "GenericModule.kvp")
    inst = read_kvp(kvp_path)

    updates = {}
    for key, value in tmpl.items():
        if key in KEEP_INSTANCE and key in inst:
            continue
        if key == "App.AppSettings":
            # Keep every setting the instance already has, add new defaults.
            merged = json.loads(value or "{}")
            merged.update(json.loads(inst.get(key) or "{}"))
            updates[key] = compact(merged)
        elif key == "App.Ports":
            updates[key] = with_ports_of(tmpl_ports, inst.get(key))
        elif key in inst or key not in upstream:
            # Keys AMP dropped from the instance as obsolete stay dropped; keys new to this template are added.
            updates[key] = resolve(value)
    updates["Meta.OriginalSource"] = source_name
    write_kvp_updates(kvp_path, updates)

    shutil.copyfile(os.path.join(src, root + "config.json"), os.path.join(inst_dir, "configmanifest.json"))
    shutil.copyfile(os.path.join(src, root + "metaconfig.json"), os.path.join(inst_dir, "metaconfig.json"))

    # Server config template, normally downloaded by the update stage matching the release version.
    release = json.loads(inst.get("App.AppSettings") or "{}").get("ReleaseVersion")
    with open(os.path.join(src, root + "updates.json"), encoding="utf-8-sig") as f:
        stages = json.load(f)
    for s in stages:
        if s.get("UpdateSourceArgs") == "AMP_serverconfig.json" and s.get("UpdateSourceConditionValue") == release:
            fname = s["UpdateSourceData"].rsplit("/", 1)[-1]
            target = os.path.join(inst_dir, root)
            os.makedirs(target, exist_ok=True)
            shutil.copyfile(os.path.join(src, fname), os.path.join(target, "AMP_serverconfig.json"))
            break

    print(f"    {name}: instance files -> {tmpl.get('Meta.DisplayName')} v{tmpl.get('Meta.ConfigVersion')}")

# ---- 3. ADS deployment record (instances.json) -------------------------------

# Template keys ADS never stores in DeploymentArgs (they're per-instance settings).
NOT_IN_ARGS = {"App.AppSettings", "App.MaxUsers", "App.RemoteAdminPassword", "App.UseRandomAdminPassword",
               "App.PersistRandomPassword", "Limits.DozeDelay", "Limits.SleepDelayMinutes",
               "Limits.SleepMode", "Limits.SleepOnStart"}
P = "GenericModule."

with open(instances_json, encoding="utf-8-sig") as f:
    records = json.load(f)

for name in names:
    rec = next((r for r in records if r.get("InstanceName") == name), None)
    if rec is None:
        print(f"    {name}: WARNING - not found in instances.json, skipped")
        continue
    old = rec.get("DeploymentArgs") or {}
    new = {k: v for k, v in old.items() if not k.startswith(P)}  # Core.*, FileManagerPlugin.*, RCONPlugin.* stay
    for key, value in tmpl.items():
        if key in NOT_IN_ARGS and P + key not in old:
            continue
        if key == "App.ApplicationIPBinding" and P + key in old:
            new[P + key] = old[P + key]
        elif key == "App.Ports":
            new[P + key] = with_ports_of(tmpl_ports, old.get(P + key))
        elif key in NOT_IN_ARGS:
            new[P + key] = old[P + key]
        else:
            new[P + key] = resolve(value)
    new[P + "Meta.OriginalSource"] = source_name
    rec["DeploymentArgs"] = new
    rec["ModuleDisplayName"] = tmpl.get("Meta.DisplayName", rec.get("ModuleDisplayName"))
    print(f"    {name}: ADS deployment record -> {rec['ModuleDisplayName']}")

tmp = instances_json + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(records, f, indent=2, ensure_ascii=False)
os.replace(tmp, instances_json)
PY

# ------------------------------------------------------- Start again --

trap - ERR
restart_all

echo
info "Done. Open each instance in AMP and check the bind IP settings."
info "To undo: stop ADS and the instances, copy $INSTANCES_JSON.bak-$STAMP back over instances.json,"
info "and copy the files in each <instance>/template-backup-$STAMP/ back into the instance."
