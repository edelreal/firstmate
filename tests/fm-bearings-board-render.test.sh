#!/usr/bin/env bash
# Behavior tests for the shipped bearings board renderer
# (.agents/skills/bearings/assets/board-template.html), exercised through a real
# `fm-bearings-board.sh build` and then executed under the minimal DOM shim in
# tests/assets/board-render-harness.mjs. The assertions are on what the page
# renders - row badges, the stat strip, the empty state - never on the
# template's source text.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BOARD="$ROOT/bin/fm-bearings-board.sh"
HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
TMP_ROOT=$(fm_test_tmproot fm-bearings-board-render)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  # A build starts a listener for the board it publishes. Registered with
  # tests/lib.sh, not with a shell array: make_home runs inside a command
  # substitution, where an array append never reaches the caller.
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  mkdir -p "$home/state" "$home/data" "$home/lavish-state"
  fakebin=$(fm_fakebin "$home")
  # The build proves the board session is live before it arms anything, so the
  # stub reports the opened shape the real lavish-axi emits, and records that
  # session in this home's own store. The listener resolves its server from that
  # store; the machine-wide default has no session for this board.
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$FM_HOME/lavish-open" ] \
      || printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$(cat "$FM_HOME/lavish-open")"
    ;;
  poll)
    # The build's listening sample can land before this process resolves a
    # session. Recording entry makes that gap observable: a claim that dies
    # without reaching poll is not a listener.
    printf 'entered\n' > "$FM_HOME/stub-poll"
    # Bounded, so a listener that escapes its test stops on its own.
    while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
    exit 75
    ;;
  *)
    real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    printf '%s\n' "$real" > "$FM_HOME/lavish-open"
    jq -n --arg file "$real" \
      '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
      > "$LAVISH_AXI_STATE_DIR/state.json"
    printf 'session:\n  status: opened\n'
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s\n' "$home"
}

# The build treats a claimed runner as listening before that runner resolves a
# Lavish session. Wait until the stub poll is entered or the source is no longer
# live, and require both: a claim that dies in the gap is the flake.
require_listener_reached_poll() {  # <home>
  local home=$1 i=0 owner=''
  while [ "$i" -lt 40 ]; do
    i=$((i + 1))
    owner=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
      LAVISH_AXI_STATE_DIR="$home/lavish-state" \
      "$ROOT/bin/fm-procevent.sh" list 2>/dev/null \
      | awk 'NR > 1 { print $3; exit }')
    if [ -s "$home/stub-poll" ] && [ "$owner" = live ]; then
      return 0
    fi
    case "$owner" in
      none|orphaned)
        if [ -s "$home/stub-poll" ]; then
          fail "the board listener reached the Lavish poll and then exited (owner: $owner)"
        fi
        fail "the board listener exited before it reached the Lavish poll (owner: $owner)"
        ;;
    esac
    sleep 0.05
  done
  fail "the board listener did not reach the Lavish poll (owner: ${owner:-none})"
}

# Build the board from <underway-json> plus <charted-json> and return what the
# renderer produced; <answers-json> names cards for the harness to answer last.
render_board() {  # <home> <underway-json> <charted-json> [charted_more] [charted_warning_more] [calls-json] [answers-json]
  local home=$1 underway=$2 charted=$3 more=${4:-0} warning_more=${5:-0} data="$1/payload.json"
  jq -n --argjson underway "$underway" --argjson charted "$charted" \
    --argjson more "$more" --argjson warning_more "$warning_more" --argjson calls "${6:-[]}" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, captains_call:$calls, underway:$underway, landed:[],
    charted:$charted, charted_more:$more, charted_warning_more:$warning_more}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  node "$HARNESS" "$home/.lavish/bearings-board.html" "${7:-[]}" \
    || fail "the built board could not be rendered"
}

# Two live tasks wait on the captain, after a merge card on other work: one
# worker asks a question, and one draft PR awaits review with a demo, a test
# plan, and a Linear comment to approve.
WAITING_UNDERWAY='[
  {"id":"other-ship","repo":"sample","name":"Other ship","state":"working","kind":"ship","doing":"PR green"},
  {"id":"eng-709-review-fixes","repo":"joist","name":"ENG-709 review fixes","state":"awaits decision",
   "awaits":"decision","kind":"ship","doing":"asks for the overlay batch cap"},
  {"id":"eng-709-draft-pr","repo":"joist","name":"ENG-709 draft PR","state":"awaits review",
   "awaits":"review","kind":"ship","doing":"draft PR awaits review"}
]'
waiting_calls() {  # <artifact-dir>
  local dir=$1
  mkdir -p "$dir"
  printf 'fake mp4 bytes\n' > "$dir/demo.mp4"
  printf '# Test plan\n\n- case one\n' > "$dir/test-plan.md"
  cat > "$dir/linear-comment.md" <<'EOF'
### Summary

Caps overlay **batches**; see https://github.com/example/joist/pull/796.
Second line of the same paragraph.

- one
- two
  - nested `item`

1. first
2. second

| Case | Result |
| --- | :-: |
| A \| B | pass |

```sh
echo <b>not markup</b>
```

[not a link](javascript:alert(1)) and <i>raw</i>
EOF
  jq -n --arg dir "$dir" '[
    {key:"merge.other-ship", type:"merge", repo:"sample", title:"Merge: other ship", risk:"low",
     options:[{value:"merge",label:"Merge now"}]},
    {key:"steer.eng-709-review-fixes.batch-overlay-cap", type:"steer", task:"eng-709-review-fixes",
     decision_key:"batch-overlay-cap", repo:"joist", title:"Overlay batch size",
     about:"The worker asks how many overlays one batch may carry.", decide:"Cap at 50 or 100?",
     context:["Joist renders overlays in batches."],
     options:[{value:"cap-50",label:"Cap at 50",details:["Matches the API limit."]},
              {value:"cap-100",label:"Cap at 100"}],
     recommend_value:"cap-50", allow_freeform:true},
    {key:"review.eng-709-draft-pr", type:"review", task:"eng-709-draft-pr", repo:"joist",
     title:"Review the ENG-709 draft PR", about:"The draft PR, its demo, and a Linear comment.",
     decide:"Approve and post, or say what to change.",
     options:[{value:"approve",label:"Approve and post"}], allow_freeform:true,
     links:[{label:"Draft PR", url:"https://github.com/example/joist/pull/796"},
            {label:"Demo video", file:($dir + "/demo.mp4")},
            {label:"Test plan", file:($dir + "/test-plan.md")}],
     drafts:[{label:"Linear comment on ENG-709", file:($dir + "/linear-comment.md")}]}
  ]'
}

test_waiting_rows_and_their_cards_point_at_each_other() {
  local home out
  home=$(make_home waiting-pairs)
  out=$(render_board "$home" "$WAITING_UNDERWAY" '[]' 0 0 "$(waiting_calls "$home/artifacts")")
  printf '%s' "$out" | jq -e '.error == ""' >/dev/null \
    || fail "the board rendered its fail-closed error instead of the fleet: $out"
  printf '%s' "$out" | jq -e '
    [.underway[] | .call] == ["Open card", "Decide", "Review"]
      and .row_links == [
        {row:"Other ship", label:"Open card", shown:["Merge: other ship"], scrolls_to:["bb-sec-call"], prompts:0},
        {row:"ENG-709 review fixes", label:"Decide", shown:["Overlay batch size"], scrolls_to:["bb-sec-call"], prompts:0},
        {row:"ENG-709 draft PR", label:"Review", shown:["Review the ENG-709 draft PR"], scrolls_to:["bb-sec-call"], prompts:0}]
  ' >/dev/null || fail "a waiting Underway row did not link to and deal its own card: $out"
  printf '%s' "$out" | jq -e '
    .card_rows == [
      {card:"Merge: other ship", underway:"Other ship", scrolls_to:["bb-row-0"], prompts:0},
      {card:"Overlay batch size", underway:"ENG-709 review fixes", scrolls_to:["bb-row-1"], prompts:0},
      {card:"Review the ENG-709 draft PR", underway:"ENG-709 draft PR", scrolls_to:["bb-row-2"], prompts:0}]
      and ([.call.details[] | .badges] == [["checks green"], ["worker decision"], ["review"]])
      and (.call.details[1].ctx_rows[0] == ["underway", "ENG-709 review fixes"])
      and (.call.details[2].ctx_rows[0] == ["underway", "ENG-709 draft PR"])
  ' >/dev/null || fail "a card did not name and scroll to its own Underway row: $out"
  pass "a waiting Underway row and its card link to each other without queuing anything"
}

test_worker_decision_and_review_answers_queue_their_own_keys() {
  local home out
  home=$(make_home waiting-answers)
  out=$(render_board "$home" "$WAITING_UNDERWAY" '[]' 0 0 "$(waiting_calls "$home/artifacts")" '[
    {"key":"steer.eng-709-review-fixes.batch-overlay-cap","value":"cap-50","note":"keep the API limit"},
    {"key":"review.eng-709-draft-pr","value":"approve"},
    {"key":"review.eng-709-draft-pr","note":"Tighten the summary first"}]')
  printf '%s' "$out" | jq -e '
    (.call.details | all(.prompts == 0 and .link_prompts == 0))
      and ([.answers[] | .found] == [true, true, true])
      and ([.answers[] | .prompts | length] == [1, 1, 1])
      and ([.answers[] | .prompts[0] | .tag] == ["choice", "choice", "choice"])
      and ([.answers[] | .prompts[0].data] == [
        {schema:"fm-bearings-answer.v1", question:"steer.eng-709-review-fixes.batch-overlay-cap",
         selection:"cap-50", note:"keep the API limit"},
        {schema:"fm-bearings-answer.v1", question:"review.eng-709-draft-pr", selection:"approve", note:""},
        {schema:"fm-bearings-answer.v1", question:"review.eng-709-draft-pr", selection:"",
         note:"Tighten the summary first"}])
  ' >/dev/null || fail "a worker-decision or review answer did not queue its own key and words: $out"
  printf '%s' "$out" | jq -e '
    (.call.details[1].options | map(.label)) == ["Cap at 50", "Cap at 100"]
      and (.call.details[2].options | map(.label)) == ["Approve and post"]
  ' >/dev/null || fail "a worker-decision or review card gained an option it was not given: $out"
  pass "worker-decision and review answers queue their own keys, and only answering queues anything"
}

test_review_details_show_links_and_a_rendered_draft_with_its_source() {
  local home out href
  home=$(make_home review-details)
  out=$(render_board "$home" "$WAITING_UNDERWAY" '[]' 0 0 "$(waiting_calls "$home/artifacts")")
  printf '%s' "$out" | jq -e '
    .call.details[2] as $d
    | ($d.link_items | map({text, target, follows})) == [
        {text:"Draft PR", target:"_blank", follows:true},
        {text:"Demo video", target:"_blank", follows:true},
        {text:"Test plan", target:"_blank", follows:true}]
      and $d.link_items[0].href == "https://github.com/example/joist/pull/796"
      and $d.link_items[0].where == "github.com"
      and ($d.link_items[1:] | all(.href | test("^bearings-board-files/[A-Za-z0-9._-]+$")))
      and ($d.link_items[1].href | endswith(".html"))
      and all($d.anchors[]; .target == "_blank" and .follows
        and (.href | test("^(https://|bearings-board-files/)")))
      and $d.link_prompts == 0 and $d.prompts == 0
  ' >/dev/null || fail "the review Details did not link its artifacts in new tabs: $out"
  # Every local link opens a file that really is beside the built board.
  for href in $(printf '%s' "$out" | jq -r '.call.details[2] | .link_items[1:][].href, .drafts[0].file[0].href'); do
    assert_present "$home/.lavish/$href" "the Details link $href opens nothing beside the board"
  done
  printf '%s' "$out" | jq -e --rawfile source "$home/artifacts/linear-comment.md" '
    .call.details[2].drafts as $drafts
    | ($drafts | length) == 1
      and ($drafts[0] | .label == "Linear comment on ENG-709"
        and .source == $source
        and .before == {rendered:true, source:false, toggle:"Show source"}
        and .after == {rendered:false, source:true, toggle:"Show rendered"}
        and .restored == .before
        and ([.rendered.tags[] | select(. == "h5" or . == "ul" or . == "ol" or . == "table"
            or . == "pre" or . == "strong" or . == "br")] | unique)
          == ["br", "h5", "ol", "pre", "strong", "table", "ul"]
        and .rendered.list_items == ["one", "twonested item", "nested item", "first", "second"]
        and .rendered.table == [["th:Case", "th:Result"], ["td:A | B", "td:pass"]]
        and .rendered.code == ["echo <b>not markup</b>"]
        and (.rendered.links | map(.href)) == ["https://github.com/example/joist/pull/796"]
        and (.rendered.text | contains("[not a link](javascript:alert(1)) and <i>raw</i>")))
  ' >/dev/null || fail "the draft did not render as Markdown with its exact source one click away: $out"
  pass "review Details link every artifact in a new tab and render the draft with its exact source"
}

# Build the board from <charted-json> alone and return what the renderer produced.
render() {  # <home> <charted-json> [charted_more] [charted_warning_more]
  render_board "$1" '[]' "$2" "${3:-0}" "${4:-0}"
}

charted_next_count() {  # <render-json>
  printf '%s' "$1" | jq -r '.stats[] | select(.label == "charted next") | .n'
}

test_a_warning_row_reads_as_a_repair_not_as_queued_work() {
  local home out
  home=$(make_home warning-badge)
  out=$(render "$home" '[
    {"id":"real-queued","repo":"sample","title":"Queued work","reason":"queued behind the cutover","dispatchable":true},
    {"id":"main-inventory","repo":"sample","title":"Main inventory integrity","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  printf '%s' "$out" | jq -e '.error == ""' >/dev/null \
    || fail "the board rendered its fail-closed error instead of the fleet: $out"
  printf '%s' "$out" | jq -e '
    (.charted | length) == 2
      and (.charted[0] | .title == "Queued work"
        and [.badges[] | .text] == ["waiting"] and .pickable == true)
      and (.charted[1] | .title == "Main inventory integrity"
        and [.badges[] | .text] == ["needs repair"]
        and [.badges[] | .tone] == ["danger"]
        and .pickable == false)
  ' >/dev/null || fail "a warning row did not read differently from queued work: $out"
  pass "a warning row badges needs repair while queued work keeps waiting"
}

test_warnings_are_excluded_from_the_charted_next_count() {
  local home out
  home=$(make_home warning-count)
  out=$(render "$home" '[
    {"id":"queued-one","repo":"sample","title":"One","reason":"gated","dispatchable":true},
    {"id":"warn-one","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"},
    {"id":"warn-two","repo":"sample","title":"Inventory mismatch","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(charted_next_count "$out")" = 1 ] \
    || fail "the charted next tally counted alarms as queued work: $out"
  printf '%s' "$out" | jq -e '(.charted | length) == 3' >/dev/null \
    || fail "excluding warnings from the count also dropped their rows: $out"
  pass "the charted next count counts queued work only, and still renders warnings"
}

test_the_dispatch_bar_shows_only_when_a_row_can_be_picked() {
  local home out
  home=$(make_home dispatch-none)
  out=$(render "$home" '[
    {"id":"wait-one","repo":"sample","title":"One","reason":"gated","dispatchable":false},
    {"id":"wait-two","repo":"sample","title":"Two","reason":"blocked behind one","dispatchable":false}
  ]')
  printf '%s' "$out" | jq -e '.dispatch.hidden and (.dispatch.displayed | not)' >/dev/null \
    || fail "the dispatch bar showed with no pickable row: $out"
  home=$(make_home dispatch-one)
  out=$(render "$home" '[
    {"id":"wait-one","repo":"sample","title":"One","reason":"gated","dispatchable":false},
    {"id":"ready-one","repo":"sample","title":"Ready","reason":"","dispatchable":true}
  ]')
  printf '%s' "$out" | jq -e '(.dispatch.hidden | not) and .dispatch.displayed' >/dev/null \
    || fail "the dispatch bar stayed hidden with a pickable row: $out"
  pass "the dispatch bar is not displayed until a Charted Next row can be picked"
}

test_a_board_of_only_warnings_still_reports_nothing_queued() {
  local home out
  home=$(make_home warning-only)
  out=$(render "$home" '[
    {"id":"warn-only","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(charted_next_count "$out")" = 0 ] \
    || fail "a warning-only board claimed queued work: $out"
  printf '%s' "$out" | jq -e '
    (.empty | length) == 1 and (.empty[0] | test("Nothing is queued"))
      and (.charted | length) == 1
  ' >/dev/null || fail "a warning-only board hid the warning or the empty state: $out"
  pass "a warning-only board reports nothing queued and still shows the warning"
}

test_omitted_warnings_never_count_as_more_queued() {
  local home out
  home=$(make_home warning-more)
  out=$(render "$home" '[
    {"id":"warn-visible","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]' 0 1)
  [ "$(charted_next_count "$out")" = 0 ] \
    || fail "an omitted warning was counted as queued work: $out"
  printf '%s' "$out" | jq -e '
    (.empty | length) == 1 and (.empty[0] | test("Nothing is queued"))
      and (.more == ["+1 more repair warning - ask firstmate for the full chart"])
      and ([.more[] | select(test("more queued"))] | length) == 0
  ' >/dev/null || fail "an omitted warning was labeled as more queued: $out"
  pass "omitted warnings remain separate from omitted queued work"
}

test_an_omitted_kind_keeps_the_existing_queued_rendering() {
  local home out
  home=$(make_home default-kind)
  out=$(render "$home" '[
    {"id":"with-reason","repo":"sample","title":"With reason","reason":"blocked on prep","dispatchable":true},
    {"id":"no-reason","repo":"sample","title":"No reason","reason":"","dispatchable":true}
  ]' 2)
  [ "$(charted_next_count "$out")" = 4 ] \
    || fail "an omitted kind changed the charted next tally: $out"
  printf '%s' "$out" | jq -e '
    ([.charted[0].badges[] | .text] == ["waiting"])
      and (.charted[1].badges == [])
  ' >/dev/null || fail "an omitted kind changed the existing queued badges: $out"
  pass "an omitted kind renders exactly as queued work always did"
}

test_an_underway_row_leads_with_the_task_name_and_keeps_its_run_status() {
  local home out
  home=$(make_home underway-name)
  out=$(render_board "$home" '[
    {"id":"fm-board-name-r1","repo":"firstmate","name":"Show task names on the board",
     "state":"working","kind":"ship","doing":"no-mistakes: review round 2"}
  ]' '[]')
  printf '%s' "$out" | jq -e '
    (.underway | length) == 1
      and (.underway[0]
        | .title == "Show task names on the board"
          and (.sub | test("no-mistakes: review round 2"))
          and (.sub | test("ship")) and (.sub | test("firstmate"))
          and [.badges[] | .text] == ["working"])
  ' >/dev/null || fail "an underway row did not lead with the task name: $out"
  pass "an underway row leads with the task name and still reports its run status"
}

test_an_underway_identifier_label_is_not_replaced_by_run_status() {
  local home out
  home=$(make_home underway-identifier)
  out=$(render_board "$home" '[
    {"id":"mate/child-1","repo":null,"name":"mate/child-1",
     "state":"working","kind":"secondmate","doing":"fixing the failing check"}
  ]' '[]')
  printf '%s' "$out" | jq -e '
    (.underway | length) == 1
      and (.underway[0]
        | .title == "mate/child-1"
          and (.sub | startswith("fixing the failing check · "))
          and (.title != "fixing the failing check"))
  ' >/dev/null || fail "an identifier-labelled underway row rendered as status-only: $out"
  pass "an underway identifier label is not replaced by run status"
}

test_charted_next_reads_newest_filed_first() {
  local home out
  home=$(make_home charted-order)
  out=$(render_board "$home" '[]' '[
    {"id":"oldest","repo":"sample","title":"Filed in June","reason":"queued","dispatchable":true,"filed":"2026-06-01"},
    {"id":"newest","repo":"sample","title":"Filed in August","reason":"queued","dispatchable":true,"filed":"2026-08-14T09:30:00Z"},
    {"id":"middle","repo":"sample","title":"Filed in July","reason":"queued","dispatchable":true,"filed":"2026-07-22"}
  ]')
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Filed in August", "Filed in July", "Filed in June"]
  ' >/dev/null || fail "charted next was not ordered newest filed first: $out"
  pass "charted next renders the most recently filed work first"
}

test_charted_rows_without_a_filed_date_follow_the_dated_rows_in_payload_order() {
  local home out
  home=$(make_home charted-undated)
  out=$(render_board "$home" '[]' '[
    {"id":"undated-first","repo":"sample","title":"Undated one","reason":"queued","dispatchable":true},
    {"id":"dated","repo":"sample","title":"Dated","reason":"queued","dispatchable":true,"filed":"2026-07-22"},
    {"id":"undated-second","repo":"sample","title":"Undated two","reason":"queued","dispatchable":true,"filed":null}
  ]')
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Dated", "Undated one", "Undated two"]
  ' >/dev/null || fail "undated charted rows did not keep a stable trailing order: $out"
  pass "charted rows with no filed date follow the dated rows in payload order"
}

test_each_summary_tile_scrolls_to_the_section_it_counts() {
  local home out
  home=$(make_home tile-targets)
  out=$(render_board "$home" '[
    {"id":"uw-1","repo":"sample","name":"Running work","state":"working","kind":"ship","doing":"building"}
  ]' '[
    {"id":"queued-one","repo":"sample","title":"Queued","reason":"","dispatchable":true}
  ]')
  printf '%s' "$out" | jq -e '
    .error == ""
      and ([.stats[] | {label, scrolls_to}] == [
        {label:"need you", scrolls_to:["bb-sec-call"]},
        {label:"underway", scrolls_to:["bb-sec-underway"]},
        {label:"landed recently", scrolls_to:["bb-sec-landed"]},
        {label:"charted next", scrolls_to:["bb-sec-charted"]}])
      and all(.stats[]; .target_declared and .tag == "button" and .type == "button" and .prompts == 0)
  ' >/dev/null || fail "a summary tile lost its section target or reached the agent: $out"
  pass "each summary tile is a button that scrolls to its own declared section and queues nothing"
}

test_every_captains_call_card_takes_the_tallest_cards_height() {
  local home out
  home=$(make_home call-height)
  out=$(render_board "$home" '[]' '[]' 0 0 '[
    {"key":"merge.short","type":"merge","repo":"sample","title":"Merge: short","risk":"low",
     "options":[{"value":"merge","label":"Merge now"}]},
    {"key":"long-decision","type":"decision","repo":"sample","title":"A decision with a great deal of context to read before answering",
     "about":"This decision card carries a long about line that wraps across several lines of the card at any reasonable width, so its content is much taller than the short merge card that comes before it.",
     "decide":"Which of the several options below should the fleet adopt, given everything described above and the tradeoffs each option names in its hint?",
     "options":[
       {"value":"first","label":"First option","hint":"A hint long enough to wrap onto a second line inside the option row"},
       {"value":"second","label":"Second option","hint":"Another hint long enough to wrap onto a second line inside the option row"},
       {"value":"third","label":"Third option"}],
     "allow_freeform":true},
    {"key":"merge.medium","type":"merge","repo":"sample","title":"Merge: medium","risk":"high",
     "detail":"A detail line of moderate length that wraps once or twice.",
     "options":[{"value":"merge","label":"Merge now"},{"value":"hold","label":"Not yet"}]}
  ]')
  printf '%s' "$out" | jq -e '.error == ""' >/dev/null \
    || fail "the board rendered its fail-closed error instead of the fleet: $out"
  printf '%s' "$out" | jq -e '
    def even($pages): ($pages | length) == 3
      and ([$pages[] | .natural] | unique | length) == 3
      and ([$pages[] | .height] | unique) == [([$pages[] | .natural] | max)];
    even(.call.wide) and even(.call.narrow)
      and (.call.wide[0].height != .call.narrow[0].height)
      and ([.call.wide[] | .title] == ["Merge: short",
        "A decision with a great deal of context to read before answering", "Merge: medium"])
  ' >/dev/null || fail "Captain's Call cards of different lengths did not all take the tallest card's height: $out"
  pass "every Captain's Call card takes the tallest card's height, and again after a resize"
}

test_every_captains_call_card_opens_a_full_screen_details_view() {
  local home out
  home=$(make_home call-details)
  out=$(render_board "$home" '[]' '[]' 0 0 '[
    {"key":"explained","type":"decision","repo":"sample","title":"An explained call",
     "about":"One-line about.","decide":"One-line question?",
     "context":["First paragraph of context.",
       "See https://example.com/pr/1. A javascript:alert(1) string stays text."],
     "options":[
       {"value":"go","label":"Go ahead","hint":"short hint",
        "details":["What going ahead does.","What it costs."]},
       {"value":"wait","label":"Wait"}],
     "recommend_value":"go","allow_freeform":true},
    {"key":"merge.plain","type":"merge","repo":"sample","title":"Merge: plain","risk":"low",
     "options":[{"value":"merge","label":"Merge now"}]}
  ]')
  printf '%s' "$out" | jq -e '.error == ""' >/dev/null \
    || fail "the board rendered its fail-closed error instead of the fleet: $out"
  printf '%s' "$out" | jq -e '
    (.call.details | length) == 2
      and all(.call.details[];
        .button == {tag:"button", type:"button", label:"Details", controls:"bb-modal"}
          and .was_closed and .open and .closed_after and .prompts == 0)
      and ([.call.details[] | .title] == ["An explained call", "Merge: plain"])
  ' >/dev/null || fail "a card lacked a Details button, or it did not open and close a full-screen view without queuing anything: $out"
  printf '%s' "$out" | jq -e '
    .call.details[0] as $d
    | $d.ctx_rows == [["about","One-line about."],["decide","One-line question?"]]
      and $d.context == ["First paragraph of context.",
        "See https://example.com/pr/1. A javascript:alert(1) string stays text."]
      and $d.none == []
      and $d.links == ["https://example.com/pr/1"]
      and ($d.options | map(.label)) == ["Go ahead", "Wait", "Reconcile"]
      and $d.options[0] == {label:"Go ahead", rec:true, hint:"short hint",
        details:["What going ahead does.","What it costs."]}
      and $d.options[1] == {label:"Wait", rec:false, hint:null, details:[]}
  ' >/dev/null || fail "the Details view did not show the full context and every option with its details: $out"
  printf '%s' "$out" | jq -e '
    .call.details[1] as $d
    | $d.context == [] and $d.none == ["No further context was recorded for this call."]
      and ($d.options | map(.label)) == ["Merge now"]
  ' >/dev/null || fail "a card without context did not say so in its Details view: $out"
  pass "every Captain's Call card opens a full-screen Details view with its context and every option's details, queuing nothing"
}

test_an_empty_captains_call_still_shows_its_empty_state() {
  local home out
  home=$(make_home call-empty)
  out=$(render_board "$home" '[]' '[]')
  printf '%s' "$out" | jq -e '
    .call.wide == [] and .call.narrow == []
      and .call.empty == ["Nothing needs your action right now."]
  ' >/dev/null || fail "an empty Captain's Call lost its empty-state line: $out"
  pass "an empty Captain's Call still shows its empty-state line"
}

test_full_snapshot_question_reaches_the_rendered_decision() {
  local home a b reason snapshot calls out
  home=$(make_home full-decision-question)
  a='A: retain the existing workflow through the complete staged verification and preserve all current integrations until each dependency has reported its result.'
  b='B: defer the independent migration until the remaining review has finished, keeping the full fallback route and the final café / 東京 approval.'
  reason="Which route should proceed? $a $b"
  cat > "$home/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] scope-call - Choose rollout scope (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain)

## Done
EOF
  snapshot=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-bearings-snapshot.sh" --json) \
    || fail "the decision snapshot failed"
  # Composition consumes the complete recorded question directly. Options are
  # authored explicitly here, never inferred by parsing the stored prose.
  calls=$(printf '%s' "$snapshot" | jq '[.decisions_open[] | {
    key:.key,type:"decision",repo:"sample",title:"Rollout scope",decide:.question,
    options:[{value:"a",label:"Retain the workflow"},{value:"b",label:"Defer the migration"}]}]')
  out=$(render_board "$home" '[]' '[]' 0 0 "$calls")
  printf '%s' "$out" | jq -e --arg question "Choose rollout scope: $reason" --arg a "$a" --arg b "$b" '
    .error == "" and (.captains_call | length) == 1
      and (.captains_call[0] | contains($question) and contains($a) and contains($b))
  ' >/dev/null || fail "the rendered call lost its full question or final option: $out"
  pass "the complete snapshot question and options reach rendered decision text"
}

test_full_snapshot_question_reaches_the_rendered_decision
test_waiting_rows_and_their_cards_point_at_each_other
test_worker_decision_and_review_answers_queue_their_own_keys
test_review_details_show_links_and_a_rendered_draft_with_its_source
test_every_captains_call_card_takes_the_tallest_cards_height
test_every_captains_call_card_opens_a_full_screen_details_view
test_an_empty_captains_call_still_shows_its_empty_state
LONG_TITLE="Make the 'Already packed with serial' pack-screen warning readable on the smallest handheld scanner we support"
LONG_REASON="Queued, nothing blocking, waiting on the scanner vendor to confirm which firmware ships next quarter"
long_charted() {
  jq -cn --arg title "$LONG_TITLE" --arg reason "$LONG_REASON" '[
    {id:"long-gate",repo:"packsmith-app",title:$title,reason:$reason,dispatchable:true},
    {id:"long-warning",repo:"packsmith-app",title:("Repair: " + $title),reason:$reason,dispatchable:false,kind:"warning"}
  ]'
}

test_a_long_charted_row_renders_its_full_title_and_reason() {
  local home out
  home=$(make_home charted-long)
  out=$(render "$home" "$(long_charted)")
  printf '%s' "$out" | jq -e --arg title "$LONG_TITLE" --arg reason "$LONG_REASON" '
    (.charted | length) == 2
      and (.charted[0] | .title == $title and .sub == ($reason + " · packsmith-app")
        and [.badges[] | .text] == ["waiting"])
      and (.charted[1] | .title == ("Repair: " + $title)
        and .sub == ($reason + " · packsmith-app"))
  ' >/dev/null || fail "a long charted row did not render its full title and reason: $out"
  pass "a long charted row renders its full title and reason text"
}

find_chrome() {
  local c
  for c in "${FM_TEST_CHROME:-}" google-chrome google-chrome-stable chromium chromium-browser \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"; do
    [ -n "$c" ] || continue
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  return 1
}

# Lay the built board out in a real browser at phone and desktop widths and
# measure every Charted Next title and reason line: none may clip its text, and
# the long ones must wrap rather than stay on one line.
test_a_long_charted_row_wraps_instead_of_clipping_in_a_browser() {
  local home chrome probe width dom measured
  if ! chrome=$(find_chrome); then
    echo "skip: no Chrome or Chromium found for the Charted Next layout check (set FM_TEST_CHROME)"
    return 0
  fi
  home=$(make_home charted-layout)
  render "$home" "$(long_charted)" >/dev/null
  probe="$home/probe.html"
  awk '{ sub(/<\/body>/, "<script>window.addEventListener(\"load\", function () { var rows = []; document.querySelectorAll(\"#bb-charted .bb-row\").forEach(function (r) { var line = function (c) { var n = r.querySelector(c); return {clipped: n.scrollWidth > n.clientWidth, height: n.getBoundingClientRect().height, lineHeight: parseFloat(getComputedStyle(n).lineHeight)}; }; rows.push({title: line(\".bb-row__title\"), sub: line(\".bb-row__sub\"), right: r.getBoundingClientRect().right}); }); var p = document.createElement(\"pre\"); p.id = \"layout-probe\"; p.textContent = JSON.stringify({rows: rows, viewport: document.documentElement.clientWidth, pageWidth: document.documentElement.scrollWidth}); document.body.appendChild(p); });</script></body>"); print }' \
    "$home/.lavish/bearings-board.html" > "$probe"
  for width in 500 1280; do
    dom=$("$chrome" --headless=new --no-sandbox --disable-gpu --hide-scrollbars \
      --virtual-time-budget=5000 --window-size="$width,1200" --dump-dom "file://$probe" 2>/dev/null) \
      || fail "Chrome could not lay out the board at width $width"
    measured=$(printf '%s' "$dom" | node -e '
      let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
        const m = s.match(/<pre id="layout-probe">([\s\S]*?)<\/pre>/);
        const unescape = (t) => t.replace(/&quot;/g, "\"").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
        process.stdout.write(m ? unescape(m[1]) : "");
      });')
    [ -n "$measured" ] || fail "the layout probe did not report at width $width"
    printf '%s' "$measured" | jq -e '
      (.rows | length) == 2
        and all(.rows[]; (.title.clipped | not) and (.sub.clipped | not))
        and all(.rows[]; .title.height > (.title.lineHeight * 1.5))
        and all(.rows[]; .right <= $vw) and .pageWidth <= .viewport
    ' --argjson vw "$width" >/dev/null \
      || fail "a long charted row clipped or failed to wrap at width $width: $measured"
  done
  pass "a long charted row wraps its full text at phone and desktop widths in a browser"
}

test_a_long_charted_row_renders_its_full_title_and_reason
test_a_long_charted_row_wraps_instead_of_clipping_in_a_browser
test_an_underway_row_leads_with_the_task_name_and_keeps_its_run_status
test_an_underway_identifier_label_is_not_replaced_by_run_status
test_charted_next_reads_newest_filed_first
test_charted_rows_without_a_filed_date_follow_the_dated_rows_in_payload_order
test_a_warning_row_reads_as_a_repair_not_as_queued_work
test_warnings_are_excluded_from_the_charted_next_count
test_a_board_of_only_warnings_still_reports_nothing_queued
test_the_dispatch_bar_shows_only_when_a_row_can_be_picked
test_omitted_warnings_never_count_as_more_queued
test_an_omitted_kind_keeps_the_existing_queued_rendering
test_each_summary_tile_scrolls_to_the_section_it_counts
