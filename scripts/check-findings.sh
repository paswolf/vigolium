#!/usr/bin/env bash
# check-findings.sh — re-check existing findings with other models, one at a
# time, without re-running the scan. Run with --help for the full flag list.

set -uo pipefail

usage() {
    local b='' d='' g=''
    if [ -t 1 ]; then
        b=$'\033[34m'
        d=$'\033[0m'
        g=$'\033[90m'
    fi
    echo "$b check-findings.sh $d— independently re-check findings with other models"
    echo
    echo "$b MODES $d"
    echo "   (no --run)              dry-run: render one triage prompt. No model call, no writes."
    echo "   --run                   check for real. Requires --models."
    echo
    echo "$b WHAT IT DOES $d"
    echo "   Lists the project's confirmed/triaged findings at or above --min-severity"
    echo "   and asks a model to judge each alone (vigolium agent triage): confirmed,"
    echo "   false_positive or inconclusive. Ends with a verdict-per-model table, the"
    echo "   'vigolium finding mark' command for findings every model agreed on, and"
    echo "   the 'vigolium export' command for the findings that survived the re-check."
    echo
    echo "$b OPTIONS $d"
    echo "   --models A,B            model id(s), e.g. accounts/fireworks/models/glm-5p3"
    echo "                           required with --run; refuses the model that wrote the"
    echo "                           findings (deepseek-v4p1-flash)"
    echo "   --ids 9904,9918         check only these finding ids (default: all candidates)"
    echo "   --min-severity LEVEL    high (default) | critical | medium | low | info"
    echo "   --project UUID          default: the active project (~/.vigolium/active-project)"
    echo "   --duration D            10m (default). A bare number means minutes (20 = 20m);"
    echo "                           0 = no wall-clock limit (turn cap still applies)"
    echo "   --outdir DIR            finding-checks (default)"
    echo "   --only-operator         only findings from the operator agent (module_type=ai-agent)"
    echo "   --probe                 let the model re-probe the live target (may change demo"
    echo "                           state). Default is --no-probe: judge from captured traffic"
    echo "   --write                 let verdicts change the finding status. Default is"
    echo "                           --no-write: compare models without any status churn"
    echo "   --apply-consensus       after the table, apply the verdicts every model agreed on"
    echo "                           with one batched 'vigolium finding mark' per verdict;"
    echo "                           disagreements and inconclusives are listed for you"
    echo "   --by NAME               attribution for --apply-consensus (default independent-check)"
    echo "   -h, --help              this screen"
    echo
    echo "$b EXAMPLES $d"
    echo "   ./check-findings.sh"
    echo "   ./check-findings.sh --run --models accounts/fireworks/models/glm-5p3"
    echo "   ./check-findings.sh --run --ids 9904,9918,9905 --duration 0 --models m1,m2"
    echo "   ./check-findings.sh --run --only-operator --models m1 --probe --write"
    echo
    echo "$b OUTPUT $d"
    echo "   <outdir>/<model>/<id>.json   raw verdict document per check (resumable)"
    echo "   <outdir>/candidates.tsv      the list that was checked"
    echo
    echo "$b COST $d"
    echo "   every check gets its own agentic_scans row (mode=triage), but 0.5.3"
    echo "   leaves token_usage empty on those rows — read the run transcript:"
    echo "$g   jq -r '.message.usage? | select(.!=null) | [.input//0,.cacheRead//0,.output//0] | @tsv' \\"
    echo "$g     ~/.vigolium/agent-sessions/<run-uuid>/transcript-agent-triage-confirm.jsonl$d"
    echo "   sum the three columns over all rows; that reconciled with the provider"
    echo "   bill (GLM 5.3: ~\$0.40 per check, ~93% of the input cached)"
}

print_cmd() {
    local sep='' arg
    printf '  '
    for arg in "$@"; do
        printf '%s%q' "$sep" "$arg"
        sep=' '
    done
    printf '\n'
}

# Severity list for `export --severity` matching the script's --min-severity
# threshold. Empty when the threshold is not recognised (the manifest command
# already rejects that, so this only guards a future alias).
export_severity_list() {
    case ${1,,} in
        c|cr*) echo critical ;;
        h|hi*) echo critical,high ;;
        m|me*) echo critical,high,medium ;;
        l|lo*) echo critical,high,medium,low ;;
        s|su*) echo critical,high,medium,low,suspect ;;
        i|in*) echo critical,high,medium,low,suspect,info ;;
        *) echo '' ;;
    esac
}

# Split on commas, preserving empty fields.
split_csv() {
    local s=$1
    CSV=()
    while :; do
        if [[ $s == *,* ]]; then
            CSV+=("${s%%,*}")
            s=${s#*,}
        else
            CSV+=("$s")
            break
        fi
    done
}

# Split a TSV line, preserving empty fields.
split_tsv() {
    local s=$1
    TSV=()
    while [[ $s == *$'\t'* ]]; do
        TSV+=("${s%%$'\t'*}")
        s=${s#*$'\t'}
    done
    TSV+=("$s")
}

flag_help=0
flag_run=0
flag_write=0
flag_probe=0
flag_apply_consensus=0
flag_only_operator=0
flag_models=''
flag_models_set=0
flag_ids=''
flag_ids_set=0
flag_min_severity=''
flag_project=''
flag_duration=''
flag_outdir=''
flag_by=''
flag_by_set=0

while (( $# > 0 )); do
    case $1 in
        -h|--help) flag_help=1; shift ;;
        --run) flag_run=1; shift ;;
        --write) flag_write=1; shift ;;
        --probe) flag_probe=1; shift ;;
        --apply-consensus) flag_apply_consensus=1; shift ;;
        --only-operator) flag_only_operator=1; shift ;;
        --models|--ids|--min-severity|--project|--duration|--outdir|--by)
            if (( $# < 2 )); then
                echo "check-findings: option '$1' requires an argument" >&2
                usage
                exit 2
            fi
            key=$1
            val=$2
            shift 2
            case $key in
                --models) flag_models=$val; flag_models_set=1 ;;
                --ids) flag_ids=$val; flag_ids_set=1 ;;
                --min-severity) flag_min_severity=$val ;;
                --project) flag_project=$val ;;
                --duration) flag_duration=$val ;;
                --outdir) flag_outdir=$val ;;
                --by) flag_by=$val; flag_by_set=1 ;;
            esac
            ;;
        --models=*) flag_models=${1#--models=}; flag_models_set=1; shift ;;
        --ids=*) flag_ids=${1#--ids=}; flag_ids_set=1; shift ;;
        --min-severity=*) flag_min_severity=${1#--min-severity=}; shift ;;
        --project=*) flag_project=${1#--project=}; shift ;;
        --duration=*) flag_duration=${1#--duration=}; shift ;;
        --outdir=*) flag_outdir=${1#--outdir=}; shift ;;
        --by=*) flag_by=${1#--by=}; flag_by_set=1; shift ;;
        --) shift; break ;;
        -*) echo "check-findings: unknown option '$1'" >&2; usage; exit 2 ;;
        *) shift ;;
    esac
done

if (( flag_help )); then
    usage
    exit 0
fi

outdir=${flag_outdir:-finding-checks}

# A bare number is minutes: `--duration 20` is what people type, and a Go
# duration without a unit does not parse at all.
duration=${flag_duration:-10m}
case $duration in
    *[!0-9]*) ;;
    *) duration="${duration}m" ;;
esac

minsev=${flag_min_severity:-high}

P=${flag_project-}
if [[ -z $P ]]; then
    P=$(cat "${HOME:-}/.vigolium/active-project" 2>/dev/null)
    P=${P#"${P%%[![:space:]]*}"}
    P=${P%"${P##*[![:space:]]}"}
fi
if [[ -z $P ]]; then
    echo "check-findings: no --project given and no active project" >&2
    exit 1
fi

# Only a non-empty id list filters.
ids=()
if (( flag_ids_set )); then
    split_csv "$flag_ids"
    for x in "${CSV[@]}"; do
        [[ -n $x ]] && ids+=("$x")
    done
fi

mkdir -p "$outdir"
manifest="$outdir/candidates.tsv"
sel='.items[]'
if (( flag_only_operator )); then
    sel='.items[] | select(.module_type == "ai-agent")'
fi

if ! vigolium --project-uuid "$P" finding --min-severity "$minsev" --verdict confirmed,triaged -j \
    | jq -r "$sel | [.id, .severity, (.short // .module_id), .finding_hash, (.module_type // \"-\")] | @tsv" \
    > "$manifest"
then
    echo "check-findings: could not list findings for project $P" >&2
    exit 1
fi

n=$(awk 'END { print NR }' "$manifest")
echo "project $P · $n candidate(s) at severity >= $minsev · outdir $outdir"

if (( ! flag_run && ! flag_apply_consensus )); then
    first_line=''
    IFS= read -r first_line < "$manifest" || true
    split_tsv "$first_line"
    first_id=${TSV[0]:-}
    first_sev=${TSV[1]:-}
    first_claim=${TSV[2]:-}
    echo "dry-run: rendering the triage prompt for #$first_id ($first_sev $first_claim)"
    vigolium --project-uuid "$P" agent triage "$first_id" --dry-run
    echo
    echo "nothing was sent and nothing was written. --run --models <id,...> checks for real; --help lists the flags."
    exit 0
fi

if (( ! flag_models_set )); then
    echo "check-findings: --run needs --models, e.g. --models accounts/fireworks/models/glm-5p3 (see --help)" >&2
    exit 1
fi
split_csv "$flag_models"
models=("${CSV[@]}")
for m in "${models[@]}"; do
    case $m in
        *deepseek-v4p1-flash*)
            echo "check-findings: refusing to check findings with the model that wrote them ($m)" >&2
            exit 1
            ;;
    esac
done

for m in "${models[@]}"; do
    mname=${m##*/}
    mdir="$outdir/${m//\//_}"
    mkdir -p "$mdir"
    echo "== $mname"
    tocheck=0
    while IFS= read -r line || [[ -n $line ]]; do
        split_tsv "$line"
        id=${TSV[0]:-}
        sev=${TSV[1]:-}
        claim=${TSV[2]:-}
        fhash=${TSV[3]:-}
        if (( ${#ids[@]} > 0 )); then
            found=0
            for want in "${ids[@]}"; do
                if [[ $id == "$want" ]]; then
                    found=1
                    break
                fi
            done
            (( found )) || continue
        fi
        out="$mdir/$id.json"
        if [[ -f $out ]] && jq -e '.items[0].verdict' "$out" >/dev/null 2>&1; then
            echo "   skip #$id (already checked)"
            continue
        fi
        tocheck=$((tocheck + 1))
        echo "   → #$id $sev $claim"
        triage_args=(--provider openai-compatible --model "$m" --max-duration "$duration")
        if (( ! flag_probe )); then triage_args+=(--no-probe); fi
        if (( ! flag_write )); then triage_args+=(--no-write); fi
        if ! vigolium --project-uuid "$P" agent triage "$id" \
            "${triage_args[@]}" -j > "$out"
        then
            echo "     ✖ check failed for #$id (see $out)"
        fi
    done < "$manifest"
    if (( tocheck == 0 )); then
        echo "   nothing to check (all cached, or no id matched)"
    fi
done

echo
confirmed_hashes=()
fp_hashes=()
open_items=()
printf '%-7s %-9s %-34s' id severity claim
for m in "${models[@]}"; do
    printf ' %-18s' "${m##*/}"
done
printf '\n'
while IFS= read -r line || [[ -n $line ]]; do
    split_tsv "$line"
    id=${TSV[0]:-}
    sev=${TSV[1]:-}
    claim=${TSV[2]:-}
    fhash=${TSV[3]:-}
    if (( ${#ids[@]} > 0 )); then
        found=0
        for want in "${ids[@]}"; do
            if [[ $id == "$want" ]]; then
                found=1
                break
            fi
        done
        (( found )) || continue
    fi
    verdicts=()
    for m in "${models[@]}"; do
        mdir="$outdir/${m//\//_}"
        vfile="$mdir/$id.json"
        if v=$(jq -r 'if .ok == false then "failed" else (.items[0].verdict // "no verdict") end' "$vfile" 2>/dev/null); then
            verdicts+=("$v")
        else
            verdicts+=("not-run")
        fi
    done
    printf '%-7s %-9s %-34s' "$id" "$sev" "${claim:0:32}"
    for v in "${verdicts[@]}"; do
        printf ' %-18s' "$v"
    done
    printf '\n'
    if (( ${#verdicts[@]} == 0 )); then
        continue
    fi
    uniq_verdicts=()
    while IFS= read -r uv; do
        uniq_verdicts+=("$uv")
    done < <(printf '%s\n' "${verdicts[@]}" | sort -u)
    if (( ${#uniq_verdicts[@]} == 1 )); then
        case ${uniq_verdicts[0]} in
            confirmed) confirmed_hashes+=("$fhash") ;;
            false_positive) fp_hashes+=("$fhash") ;;
            *) open_items+=("#$id $sev → ${uniq_verdicts[0]}") ;;
        esac
    else
        joined=${verdicts[0]}
        for ((i = 1; i < ${#verdicts[@]}; i++)); do
            joined+="/${verdicts[i]}"
        done
        open_items+=("#$id $sev → $joined")
    fi
done < "$manifest"

by=independent-check
if (( flag_by_set )); then
    by=$flag_by
fi

echo
if (( ${#confirmed_hashes[@]} == 0 && ${#fp_hashes[@]} == 0 && ${#open_items[@]} == 0 )); then
    echo "no verdicts recorded yet — nothing to apply"
    exit 0
fi

if (( ${#confirmed_hashes[@]} > 0 )); then
    cmd=(vigolium --project-uuid "$P" finding mark "${confirmed_hashes[@]}" --as confirmed --by "$by" --note "independent check: every model agreed on confirmed")
    echo "unanimous confirmed — ${#confirmed_hashes[@]} finding(s):"
    print_cmd "${cmd[@]}"
    if (( flag_apply_consensus )); then
        if ! "${cmd[@]}"; then
            echo "  ✖ mark failed"
        fi
    fi
fi
if (( ${#fp_hashes[@]} > 0 )); then
    cmd=(vigolium --project-uuid "$P" finding mark "${fp_hashes[@]}" --as false_positive --by "$by" --note "independent check: every model agreed on false positive")
    echo "unanimous false positive — ${#fp_hashes[@]} finding(s):"
    print_cmd "${cmd[@]}"
    if (( flag_apply_consensus )); then
        if ! "${cmd[@]}"; then
            echo "  ✖ mark failed"
        fi
    fi
fi
if (( ${#open_items[@]} > 0 )); then
    echo
    echo "needs a human look — ${#open_items[@]} finding(s) with no agreement"
    echo "  (re-run those ids with --probe, or check them with a second model):"
    for x in "${open_items[@]}"; do
        echo "    $x"
    done
fi
if (( ! flag_apply_consensus )); then
    echo
    echo "add --apply-consensus to run the mark commands above"
fi

# The next step after triage: export the findings that survived it. The
# --verdict filter keeps the unanimous false positives out of the report, and
# --severity mirrors the threshold this run checked at.
export_sevs=$(export_severity_list "$minsev")
export_cmd=(vigolium --project-uuid "$P" export --only findings --verdict confirmed,triaged)
if [[ -n $export_sevs ]]; then
    export_cmd+=(--severity "$export_sevs")
fi
export_cmd+=(--format html,markdown -o vigolium-report)
echo
if (( flag_apply_consensus )); then
    echo "export the surviving findings (confirmed/triaged; consensus false positives excluded):"
else
    echo "after applying consensus, export the surviving findings (confirmed/triaged; false positives excluded):"
fi
print_cmd "${export_cmd[@]}"
