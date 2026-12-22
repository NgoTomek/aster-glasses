"""Jobs on OpenClaw (design §4.3-§4.7; WIRE.md §8-§12; critique B5, B6, B11, B12, S16, S24).

One OpenClaw session per job, labelled "Aster · <label> · <jobId>": the label carries the job id, so it is unique and
a restarted bridge finds (adopts) its session by label instead of creating a second one.

- Start: sessions.list {label}, then sessions.create {label, message, idempotencyKey} (incognito for an off-the-record
  job when the gateway granted operator.admin; without it the job runs as a plain session), then
  sessions.messages.subscribe and `started`. At most config.max_jobs runs at once; a job beyond them posts "Waiting for
  a free slot" once and starts when one frees. While halted, and while the gateway is down or incompatible, jobs wait.
  After a start they also wait for the lane's first inbox reply, whose halted flag says whether a stop came meanwhile
  (the restart window: no recorded decision or steer goes and nothing is allowed on the freedom setting either).
  sessions.create goes out at most once per job (createSent, saved before it goes): a job whose create went out but
  whose session OpenClaw does not show is failed lost, never created twice. When the lookup by label is refused, the
  active sessions are looked through instead. The last 200 closed job ids are kept in state.json (closedJobs), so a
  job event delivered again after a restart never runs again.
- Text: chat deltas (or, until one arrives, narration snapshots and the assistant's session.message, the subscribed
  session's live message event) feed jobtext.TextFeed; STEP and FOUND lines become progress, paced by
  throttle.ProgressThrottle (session.message is progress only, never a result). Every event that names a sessionKey is
  matched by it, never by one runId: a job's later runs, after an answer or a steer, get new run ids (B12). An agent
  event (AgentEvent) names no session, only its run, so it is matched by a run id the job knows, and one that comes
  first waits (its tool name only) until the job learns that run. A final marked `yielded` is not terminal (B12).
  A terminal final's ASTER_RESULT becomes the result; without one, one repair turn, then an unsure result.
- Questions: question.list every 1.5 s. A record with a secret question is cancelled at once with a notice and never
  relayed (S16). So is one that asks for a password, a one-time code, a PIN or a key without being marked secret, and
  one whose card would show a secret (a question or yes/no whose header, question or options name one, a pin in lower
  case too when a word makes it a noun or a value of 3 digits stands beside it), except that one shaped as a yes/no is
  answered its no. A key-shaped value in a confirm or a question card is shown as [hidden] (jobtext.redact), as it is
  in every text the agent writes that reaches the phone (STEP and FOUND lines, results, failed texts:
  jobtext.clean_text), and so is a value that a secret's name labels: after the name in a confirm's title, target and
  preview, an approval's and the option Approve answers (jobtext.hide_named_values), on the next line when the name
  ends its line (jobtext.hide_named_text), and whole under a label that names one (jobtext.hide_named): a confirm's
  preview under such a header or confirm_* head, an approval's under such a title, and under such a job label a
  progress step's value words and every found line (so every line of the estimate). A confirm_*
  question is a confirm, and so is one that names an act as him (sending, posting, deleting, submitting, signing up or
  messaging, and plain synonyms such as email, reply, forward, text, share, accept, upload, remove, unsubscribe,
  cancelling something, book, buy, order or pay; the order of things and a book are none: "Order of the slides?", "Book
  or film?"), or one whose options are exactly one go-ahead plus a no (a yes/no pair is one; it is a send when it
  messages someone: "WhatsApp Sam: …?", "Tell Sam …?") (B5). Approve answers the go-ahead option, and the card shows
  that option when it says more than "do it". Any other is a question with 0-4 options (B12). A record of 2-3 questions
  is asked one at a time and answered in one question.resolve. A send or a post shows its whole text, never cut (rule 2
  asks for it after the colon; a message-send approval's plugin detail, an external-post approval's plugin detail or
  description, or an exec's command; the whole question when it is asked without a confirm_ id): one that passes 280
  code points, counted before any secret is hidden, or that goes to more than 5 people, is answered "Don't" (or denied)
  at once and never reaches the phone, with a line for the Jobs detail and a steer the run can act on (WIRE.md section
  8): for an exec's command, by how much to shorten it. So is a confirm_send or confirm_post with no text after a
  colon, at once, a plugin's message-send approval with no detail (its description may be only a summary), a send or
  a post whose text holds an invisible character the phone refuses to show (it would go out unseen), and an acting
  yes/no whose question passes 280 code points (it may be a message in a form no list names).
  Payments are parked: a confirm with an amount of money in it (unless it sends information about
  that amount: the price of it, a bill or fare details, a message's body), or one that would book, buy, order, pay,
  check out (a checkout button pressed too), charge, enter, save or use a card or wallet, start a trial that takes one,
  approve a transfer or a charge, reserve, subscribe, donate, bet or bid, is
  answered no at once with notice payment_denied and never reaches the phone, even while another item is open (a
  record of several questions is cancelled whole); so is a plain choice about paying, by the phone's own question rules
  (plain_payment: a card or a wallet named, a tip or a deposit offered, a priced seat, "Put £84 on my card?" over "OK"
  and "Change it"), cancelled at once with the notice and a steer, since nothing could answer it on the phone; every
  text is read with its accents, fullwidth letters and invisible characters folded away (_read), as the phone reads it;
  a send of a price or of what was already paid stays his to decide,
  and an ordinary question or an informational send is never refused (the order of things, a book, looking at the
  reviews, the message verbs). Each text is read up to 16,384 code points, and an acting confirm with a longer one is
  a payment.
- Resolves and aborts wait 30 s for their reply. Only a refusal of what was sent re-opens the item with the same ref
  (S24); APPROVAL_NOT_FOUND means answered elsewhere or expired, and UNAVAILABLE (or any retryable refusal) is tried
  again. question.resolve says INVALID_REQUEST both for an answer OpenClaw does not take and for a record no longer
  pending, so question.get decides: a record answered, cancelled or expired meanwhile is reported as what happened (a
  confirm answered elsewhere as approved or denied by its answer), never as "rejected"; without that evidence (or when
  question.get fails) it stays a rejection.
  approval.resolve answers every contender with the first answer's record: applied false means another answer came
  first, and the phone hears what OpenClaw recorded (approved, denied, expired or cancelled; by elsewhere, or timeout
  for expired), never Aster's own unapplied decision, also for a fail-closed deny.
  A decision is marked sent in state.json before it goes out; one whose reply never came (or that went out just before
  a crash) is tried again, and a retry refused as gone, or not applied with that same decision recorded, means the
  first one landed. When OpenClaw's record shows something else (question.get: another answer, picked in the Control
  UI meanwhile, or an expiry; approval.resolve: another decision), the phone hears that, never Aster's own decision.
- Approvals (session.approval, exec/plugin.approval.requested, the pending set in each subscribe reply (the
  SessionApprovalReplay: one raised while the bridge was away is not sent again as an event), and the 3 s list
  backstop, whose items match a job by sessionKey, sourceSessionKey (PendingApprovalSnapshot has no sessionKey), their
  request's sessionKey, or a run id of the job): payment and standing-grant
  scopes are denied at once with a notice (a payment is also any scope whose kind names paying, buying, a checkout,
  an order, a booking, a reservation, a subscription or a donation, or that carries an amount, currency, price or
  total, and an unscoped plugin approval whose title, description or detail would pay, as a payment question would);
  message-send and external-post scopes are confirms (a plugin's message-send with no detail is declined with a steer,
  WIRE.md section 8); an unscoped exec approval is allowed once at once under
  ASTER_BRIDGE_EXEC=auto, else a "Run this?" confirm; plugin and system-agent approvals are confirms, and so is any
  scope this bridge does not know. allow-once only when allowedDecisions lists it
  (B12), else a deny with a log line for the Jobs detail (also for an exec approval that names none); never
  allow-always. An approval allowed by ASTER_BRIDGE_EXEC=auto is logged by id and kind, never its command. While the
  gateway is incompatible (connected, but the bridge takes no jobs there) a job's approvals are denied, its confirm
  questions answered no and nothing is relayed: a protocol the bridge refuses jobs on does not label them. One open
  item per job: the next waits until the phone's item is resolved, and an item already past its time is never shown
  (a confirm is denied).
- Confirms fail closed (B5): at min(OpenClaw's expiry - 5 s, 120 s after the bridge first saw it), at a stop
  everything, at a revoke and after 60 s without aster-api, the bridge answers "Don't" (or denies) and posts resolved
  denied/timeout. The 120 s run while an item waits behind another one: a confirm or approval that reaches that time
  unseen is answered no (or denied) without ever reaching the phone, and one relayed late keeps its first-seen time.
- Deadlines count running time only: time spent asking him is left out, and no wrap-up steer goes while an item is
  open (B11). The wrap-up steer at wrapSec; at hardSec a final the bridge missed (chat.history) still wins, else the run
  is aborted and the result is built from the found lines (estimate), or failed timeout. "Keep looking" moves a job to
  the extended deadlines once.
- Stop everything (B6): a page's last stop_all first; every open Aster confirm answered no; cancelled stop_all per Aster
  job at once; every running or queued session on the gateway aborted (his own too); every pending question answered no
  when it is a confirm (B5), else cancelled, and every approval denied; enabled cron jobs paused when admin (every page
  of cron.list, 200 a page, read before any is paused). The one notice halted goes only once all of that landed, with
  the counts of every attempt, so the phone's "machine not answering" stays honest. The stopped Aster sessions are kept
  in state.json (stopKeys) and aborted on every reconnect until it lands, also after a resume, with their open items
  answered no first; the rest is tried again after a reconnect, or every 30 s at most, until a resume makes it moot
  (then no halted notice). Resume re-enables the paused cron jobs. A revoke keeps the runs it could not abort the same
  way.
- Unbound runs: a job whose sessions.create went out but whose answer never came (createSent, no key: a create
  timeout, a dropped socket, a crash mid-create) may be running on OpenClaw. Whatever forgets such a job (a revoke, an
  unpair, pairing again, a stop everything, his cancel) keeps its session label (state.json stopLabels). The label is
  looked up (sessions.list by label, then the active sessions): a session with it is stopped as a stopped Aster
  session is (its open items answered no, then its run aborted); OpenClaw showing none means the create never landed.
  A label that cannot be looked up yet stays kept, tried again after a reconnect or every 30 s.
- Reconnect: each started job's session row is looked up (sessions.list by label, the job's key deciding before the
  label; when that shows none, the active sessions by key): gone, or failed, interrupted, killed or timed out, is
  failed lost with its found lines unless its history holds a final; running is adopted; done is read back from
  chat.history; a status no release so far has is left to the deadlines. A session row read every 10 s carries the
  cost guard (B12): over config.job_cost_cap_usd (else over the token cap) the run is aborted, failed budget. The same
  read catches a final the bridge missed: a row that says done, for a job that is not asking him and whose last final
  was not a yield, is read back from chat.history (an ASTER_RESULT closes the job; a final without one gets the one
  repair turn). The questions are looked at first, so a run that ended its turn to ask him is not taken as finished;
  a reconnect follows the same rule. Design §4.3's per-run seq-gap reload is not built: this row read covers it.

The bridge approves nothing without a lane decision, never relays a secret, and never sends allow-always.
Payload shapes follow the published schema of 2026.8.1, 2026.9.34 (extended-stable) and 2026.10.7, read leniently
(an unknown key is ignored); untyped ones (the question and approval lists, cron.list, chat.history, tool events) are
read more leniently still. How OpenClaw behaves is not verified: the VM settles it (§15).
"""

from __future__ import annotations

import asyncio
import copy
import logging
import re
import secrets
import time
import unicodedata
import uuid
from collections import deque
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import NamedTuple

from . import jobtext
from . import protocol_keys as pk
from .gateway import GatewayError, GatewayNotReady, GatewayRefused
from .jobtext import clean_text, cut, one_line, redact
from .runtime import JobRun, PendingItem, Runtime, kind_limits, limits_from, order_page
from .throttle import ProgressThrottle

log = logging.getLogger(__name__)

# SessionRow.status (2026.8.1: queued, running, done, failed, killed, timeout; 2026.9.34 and 2026.10.7 add interrupted)
ACTIVE = ("running", "queued")  # a run that is still going
LOST = ("failed", "interrupted", "killed", "timeout")  # a run that died or stopped unfinished (design §4.3)
DONE = ("done",)  # a run that ended its turn: its final is read back if it never came
# Any other status (one a later release adds) is left alone: no history read, no repair turn; the deadlines end the job.
HISTORY_LIMIT = 50
STOP_ACTIVE_MINUTES, STOP_LIMIT = 120, 200
ORPHANS_MAX = 256  # events for a session key (or an agent event's run) the bridge does not know yet
# The run events a job's progress and end come from. session.message is the subscribed session's live message event
# (its full transcript stream); agent events carry a run id and no session key (AgentEvent).
RUN_EVENTS = ("chat", "session.narration", "session.message", "session.tool", "agent")
EVENTS_MAX = 5000  # gateway events waiting for the tick; past it the oldest go and every started job is looked up again
HANDLED_MAX = 512
HELD_MAX = 64  # approvals the restart window holds for a decision once aster-api's halted flag is in
CLOSED_KEPT = 200  # closed job ids kept in state.json (closedJobs): a job event delivered again is never run again
LABELS_KEPT = 200  # session labels kept to look up and stop (stopLabels); a few at most in practice
EPSILON = 1e-6
RETRY_SEC = 30  # an incomplete stop or cron re-enable, with the gateway connected but failing
CRON_PAGES_MAX = 50  # cron.list pages read for one stop (10,000 jobs at 200 a page)
QUESTION = {"header": 12, "question": 160, "optionsMax": 4, "option": 40}  # WIRE.md limits.question
OPTIONS_MAX = 64  # options a Question may carry (2026.10.7's schema; 4 before): all are read, the first 4 shown
CONFIRM = {"title": 24, "target": 60, "recipients": 5, "recipient": 60, "preview": 280}  # WIRE.md limits.confirm
NOTICE_HEADER_MAX = 40
FAILED_TEXT_MAX = jobtext.FAILED_TEXT_MAX
LOG_PER_JOB = 50
RISKS = {"send": "external", "post": "public", "delete": "destructive", "allow": "other"}
APPROVAL_KINDS = pk.APPROVAL_KINDS
RESOLVE_METHODS = ("question.resolve", "approval.resolve", "sessions.abort")  # 30 s for their reply
# The gateway's own error codes (gateway-error-details, the same in 2026.8.1, 2026.9.34 and 2026.10.7): NOT_LINKED,
# NOT_PAIRED, AGENT_TIMEOUT, INVALID_REQUEST, FORBIDDEN, APPROVAL_NOT_FOUND, UNAVAILABLE. Only APPROVAL_NOT_FOUND is
# gone and only UNAVAILABLE (or any error marked retryable) is tried again. A question record that is no longer pending
# is INVALID_REQUEST too, so question.get tells that apart (_check_question).
_GONE_CODES = frozenset({"APPROVAL_NOT_FOUND"})
_RETRY_CODES = frozenset({"UNAVAILABLE"})
NOT_ONCE_LOG = "Denied a request that Aster cannot allow just once"
NO_DECISIONS_LOG = "Denied a command that named no allowed decisions"
LOST_TEXT = "The machine lost this job"
UNSHOWN_LOGS = {  # the Jobs detail's line when a send or post is declined unseen (WIRE.md section 8)
    "long": "Declined a send or post too long to show you whole (over 280 characters); the machine was asked to "
            "shorten it or leave it to you",
    "many": "Declined a send to more than 5 people, too many to show you; the machine was asked to send to fewer or "
            "leave it to you",
    "form": "Declined a send or post that came without its text, so it could not be shown to you; the machine was "
            "asked to ask again with the whole text or leave it to you",
    "command": "Declined a command that sends or posts, too long to show you whole (over 280 characters); the machine "
               "was asked to shorten it or leave it to you",
    "summary": "Declined a message the machine's tool would send without showing its text, so it could not be shown to "
               "you; the machine was asked to leave it to you",
    "hidden": "Declined a send or post whose text holds invisible characters, so it could not be shown to you whole; the "
              "machine was asked to write it again without them or leave it to you",
    "question": "Declined a yes/no too long to show you whole (over 280 characters); the machine was asked to shorten it "
                "or leave it to you",
}
FALLBACK_QUESTION = "The machine has a question"

_DENY = frozenset({"don't", "dont", "do not", "no", "nope", "no thanks", "cancel", "stop", "not now", "not yet",
                   "not today", "skip", "never", "decline", "deny", "keep", "keep it", "keep them", "leave it", "wait",
                   "later", "hold off", "do nothing", "nothing"})
_DENY_PREFIXES = ("don't ", "dont ", "do not ", "no, ")  # "Don't send", "No, keep it"
_YES = frozenset({"yes", "yep", "yeah", "ok", "okay", "sure", "go", "go ahead", "do it", "confirm", "approve", "allow",
                  "proceed", "continue"})
# Acts as him (B5). Named anywhere in the question or its options: B5's own list (sending, posting, deleting,
# submitting, signing up, messaging) and a few plain synonyms. Delete wins over post, post over send.
_ACTS = (("delete", re.compile(r"\b(?:delet\w*|eras(?:e|es|ed|ing)|trash\w*)\b", re.I)),
         ("post", re.compile(r"\b(?:post|posts|posted|posting|publish\w*|tweet\w*)\b", re.I)),
         ("send", re.compile(r"\b(?:send\w*|sent|submit\w*|sign(?:s|ed|ing)?[ -]?up|signup|messag\w*|unsubscrib\w*)\b",
                             re.I)))
# The order of things and a book, which no act is, wherever "order" or "book" would be one (by design;
# WIRE.md section 8): "order" with "of", a determiner and anything after them but a purchase (_BOUGHT_OF: a
# count of anything not put in order, an amount, the usual, a size, food or drink, tickets or seats:
# "Order of the speeches?", "Order of the day"; "Order of the usual?" and "Order of the 2
# tickets?" are purchases), with "of" and a thing put in order after it (not a number, an amount or any other noun: "the
# order of 2 tickets" is a purchase), "by" (or a colon) a sort key, of a thing put in order or a pronoun, "in which",
# or a list's parts it arranges unless what follows buys them ("Order of the slides?", "Order by price?", "How should I
# order the slides?", "Should I order them by date?"; "Order them by Friday?", "Order of fries?", "Order the pizzas by
# price?" and "Order the slides printed?" stay acts); a "book" weighed against something to read or watch ("Book or
# film?", "Book or Netflix tonight?"; "Book or skip?" and "Book or not?" book) or with a noun it names and nothing
# bookable after it ("Book club on Thursday?", "Book group this week or next?", "Book club notes"; "Book club tickets"
# and "Book club for 6" book them). The order verbs ("Confirm the order of …", _ORDER_ACT) name only the things put in
# order (_THINGS_OF). Every repeat here is bounded: linear on any text.
_COUNT = (r"(?:\d|[£$€]|(?:a\s+)?(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty"
          r"|thirty|forty|fifty|dozen|hundred|thousand)\b)")
_SORT_KEY = (r"(?:dates?|times?|prices?|costs?|names?|(?:first|last)\s+names?|surnames?|sizes?"
             r"|types?|topics?|titles?|authors?|ratings?|stars|distances?|durations?|lengths?|popularity|relevance"
             r"|numbers?|priorit(?:y|ies)|categor(?:y|ies)|colou?rs?|status|speakers?|importance|sections?|chapters?"
             r"|values?|scores?|ages?|newest|oldest|(?:most\s+)?(?:recent|popular|relevant)|departures?|arrivals?"
             r"|airlines?|stops|amounts?|totals?|(?:set|start|end|finish|stage|kick-?off|running)\s+times?)\b")
_SORTED = (r"(?:by\s+" + _SORT_KEY + r"|alphabetically\b|chronologically\b|numerically\b|(?:newest|oldest|latest"
           r"|earliest|most\s+recent|biggest|smallest|largest|highest|lowest|longest|shortest)\s+first\b)")
# What "order" arranges: a list's parts, put in order whatever follows them (_ARRANGED: "How should I order the
# slides?"), unless what follows buys them (_BOUGHT: printed, on vinyl, delivered, a price, "of the cake"); and things
# that are put in a sequence or sorted (_SEQUENCED: "Order of the photos?", "Order the flights by price?"), which
# "order" alone would buy ("Order the photos?", "Order the songs?")
_ARRANGED = (r"(?:slides?|pages?|sections?|paragraphs?|chapters?|scenes?|steps?|tasks?|rows?|columns?|fields?|layers?"
             r"|tabs?|questions?|names?|results?|lists?|topics?|points?|agenda)\b")
_SEQUENCED = (r"(?:" + _ARRANGED + r"|(?:songs?|tracks?|playlists?|photos?|pictures?|images?|videos?|clips?|files?"
              r"|folders?|documents?|docs|items?|entries|emails?|messages?|notes|contacts?|guests?|people|players?"
              r"|teams?|speakers?|stops?|visits?|places?|cities|countries|destinations?|days|nights|legs|meetings?"
              r"|events?|talks?|presentations?|acts?|courses?|dishes|episodes?|readings?|rounds?|races?|matches"
              r"|games?|options?|flights?|fares?|hotels?|trains?|results?|speech(?:es)?|toasts?|dances?|hymns?|bands?"
              r"|performers?|vows|awards?|prizes?|interviews?|sessions?|panels?|workshops?|rides?|sights|attractions?"
              r"|museums?|heats?|presenters?|answers?|books?|films?|movies?|seasons?|levels?|candidates?"
              r"|priorit(?:y|ies)|appointments?|errands?|jobs?|chores?|lessons?|class(?:es)?|lectures?|exams?"
              r"|subjects?|drills?|exercises?|sets?|poses?|albums?|artists?|receipts?|invoices?|expenses?|statements?"
              r"|bills?)\b)")
_DOCUMENT = (r"(?:reports?|presentations?|decks?|books?|documents?|docs?|talks?|essays?|papers?|articles?|lists?|plans?"
             r"|agenda|proposals?|briefs?|contracts?|thes[ie]s|websites?|sites?|apps?|files?|folders?|notes|minutes"
             r"|meetings?|shows?|albums?|playlists?|courses?|stor(?:y|ies)|novels?|scripts?|speech(?:es)?|pitch(?:es)?"
             r"|guides?|manuals?|newsletters?|emails?|letters?|forms?|surveys?|exams?|tests?|slides?|pages?|sections?"
             r"|chapters?|lessons?|lectures?|podcasts?|videos?|films?|episodes?|series|projects?|tasks?"
             r"|itinerar(?:y|ies)|events?|programmes?|programs?|schedules?|timetables?)\b")
_BOUGHT = (r"(?:\s+(?:[\w'-]+\s+){0,2}?(?:printed|printing|prints?|copies|copy|delivered|delivery|online"
           r"|on\s+(?:vinyl|cds?|dvds?|blu-?rays?|cassettes?|tapes?|records?))\b|\s+(?:for|at|from)\s+(?:[£$€]|\d)"
           r"|\s*[£$€(]\s?\d|\s+of\s+(?!(?:(?:the|this|that|these|those|my|your|our|his|her|their)\s+)?" + _DOCUMENT
           + r"))")
_THINGS_OF = (r"of\s+(?:(?:the|these|those|our|my|your|his|her|their)\s+)?(?:(?:\d{1,3}|one|two|three|four|five|six"
              r"|seven|eight|nine|ten|twelve)\s+)?(?:" + _SEQUENCED + r"|(?:play|service|events|speakers|business"
              r"|operations|precedence|appearance|importance|priority|preference|courses|dishes|acts|talks"
              r"|presentations)\b)")
# What "order of" with a determiner buys (round 10's check, must-fix 6): a count of anything not put in order ("the 2
# tickets"; "the 3 speakers" is the order of things), an amount, the usual or the same, a size, food or drink, tickets
# or seats; anything else after it is the order of things ("Order of the speeches?", "Order of the day"). The foods are
# widened (found checking that fix: "Order of the dumplings?" and "Order of the spring rolls?" were the order of
# things), leaving out those that often name something else ("the fish course", "the rice dishes", "the pasta night")
# and writing a plural where the singular would ("the wraps", not "the wrap party")
_BOUGHT_NOUNS = (r"(?:foods?|pizzas?|fries|chips|burgers?|drinks?|coffees?|teas?|lattes?|wines?|beers?|cocktails?"
                 r"|meals?|dinners?|lunch(?:es)?|breakfasts?|brunch(?:es)?|takeaways?|takeouts?|groceries|grocery"
                 r"|shopping|curr(?:y|ies)|sushi|noodles|sandwich(?:es)?|salads?|starters?|desserts?|sides?|naans?"
                 r"|biryanis?|kebabs?|wings|nuggets|tacos?|burritos?|breads?|cakes?|flowers|roses|bouquets?|tickets?"
                 r"|seats?|dumplings?|gyoza|bao|buns|dim\s+sum|(?:spring|egg|sushi|bread|sausage|cinnamon)\s+rolls?"
                 r"|samosas?|bhajis?|pakoras?|poppadoms?|bagels?|doughnuts?|donuts?|croissants?|pastries|muffins?"
                 r"|biscuits|brownies|cupcakes?|scones?|pasties|wraps|ramen|pho|steaks|nachos|falafels?|gyros"
                 r"|shawarmas?|hot\s?dogs?|ice[\s-]creams?|smoothies?|juices?|milkshakes?|sodas?|ciders?|prosecco"
                 r"|champagne|snacks?|crisps|sweets|chocolates|lasagn[ae]s?|risottos?|soups|stews|platters|oysters?"
                 r"|prawns?|mussels|espressos?|cappuccinos?|mochas?|flat\s+whites?|pints?)\b")
_BOUGHT_OF = (r"(?:[\d£$€]|(?:a\s+)?(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty"
              r"|thirty|forty|fifty|dozen|hundred|thousand)\b|(?:usual|same|lot|whole\s+lot|regulars?|large|small"
              r"|medium|big|extra|double|single|family|jumbo|mini)\b|(?:[\w'-]+\s+)?" + _BOUGHT_NOUNS + r")")
_ORDER_THINGS = (r"\s*[:,\u2013\u2014-]\s*" + _SORTED + r"|\s+(?:" + _THINGS_OF + r"|in\s+which\b|" + _SORTED
                 + r"|(?:(?:the|these|those|this|that|my|your|our|his|her|their|all\s+the)\s+)?" + _ARRANGED
                 + r"(?!" + _BOUGHT + r")|(?:them|it|these|those|(?:(?:the|this|that|my|your|our|all\s+the)\s+)?"
                 + _SEQUENCED + r")\s+" + _SORTED + r"|of\s+(?:the|these|those|our|my|your|his|her|their)\s+(?!"
                 + _BOUGHT_OF + r")[^\W\d_])")  # what follows "order" when it is the order of things
_ORDER_OF_THINGS = r"(?!" + _ORDER_THINGS + r")"
_BOOKABLE = (r"(?:tickets?|seats?|tables?|rooms?|places?|spots?|slots?|passes|pass|spaces?|venues?|dinners?"
             r"|lunch(?:es)?|breakfasts?|brunch(?:es)?|meals?|drinks|trips?|tours?|sessions?|class(?:es)?|lessons?"
             r"|appointments?|events?|part(?:y|ies)|stays?|holidays?|flights?|trains?|hotels?|taxis?|cabs?|cars?"
             r"|rides?|courts?|pitch(?:es)?|lanes?|packages?|deals?|memberships?|subscriptions?|orders?|deliver(?:y|ies)"
             r"|bookings?|stalls?|stands?|booths?|pickups?|collections?|copies)\b")
_BOOK_NOUNS = (r"(?:clubs?|reviews?|lists?|fairs?|launch(?:es)?|signings?|swaps?|sales?|shops?|stores?|titles?|covers?"
               r"|series|reports?|recommendations?|suggestions?|choices?|chapters?|characters?|genres?|shel(?:f|ves)"
               r"|cases?|ends|groups?)\b")
# What a book is weighed against, to read or watch: "book or X" (also "vs", "/" or ",") is a book only beside one of
# these ("Book or film?", "Book, film or podcast?"); any other X keeps "book" an act ("Book or skip?", "Book or shop
# around?", "Book or tomorrow?"): fail closed, a closed list of what makes it a noun
_MEDIA = (r"(?:films?|movies?|audio-?books?|e-?books?|kindles?|podcasts?|shows?|series|tv|television|magazines?"
          r"|games?|plays?|comics?|albums?|documentar(?:y|ies)|articles?|newspapers?|papers?|musicals?|operas?"
          r"|cinemas?|theatres?|theaters?|netflix|youtube|telly|radio|music|(?:board|video|card)\s+games?|puzzles?"
          r"|crosswords?)\b")
_OR = r"(?:\s*/\s*|\s+(?:vs\.?|versus|or)\s+)(?:(?:a|an|the)\s+)?"  # "or", "vs" or "/", and a determiner
_WEIGHED = (r"(?:" + _OR + _MEDIA + r"|\s*,\s*(?:(?:a|an|the)\s+)?" + _MEDIA
            + r"(?=\s*(?:,|or\b|and\b)))")  # "Book or film?", or a list of them: "Book, film or podcast?"
_BOOK_NOUN = (_WEIGHED + r"|\s+" + _BOOK_NOUNS + r"(?!\s+" + _BOOKABLE + r"|\s+for\s+" + _COUNT + r")")
_A_BOOK = r"(?!" + _BOOK_NOUN + r")"  # after "book": it is a book, not booking one
# A plain choice that asks which book, or weighs a book against something to read or watch ("Which book do you
# want?", "Book or film?", "Film or book?"), names a book as a thing: its options' book names are books ("Book 1",
# "Book A", "Book two", "Book: Dune", "Book"), unless an option says no, which makes the other one go ahead (act_of).
# An option that books something ("Book the Hilton (£120)", "Book it", "Book row A", "Book at Foyles") books it, and
# "the book festival" or "the book club" in a question names no book to pick. Round 10's check, should-fix 7: "which"
# or "what" book asks which book only when no book noun or bookable thing follows ("Which book fair hotel?" asks which
# hotel); "Book: X" or "Book – X" is a book's name only when X holds no amount, time or count ("Book: Hilton (£120)",
# "Book – 19:30" book), and "Book 2" or "Book A" only under a question that asks which book (_book_names).
_BOOK_WHICH = (r"\b(?:which|what|whose)\s+(?:[\w'-]+\s+)?books?\b(?!\s+(?:" + _BOOK_NOUNS + r"|" + _BOOKABLE
               + r"))")
_BOOK_THING = re.compile(r"(?i)" + _BOOK_WHICH + r"|\bbooks?(?=" + _WEIGHED + r")|\b"
                         + _MEDIA + r"(?:" + _OR + r"|\s*,\s*)books?\b|\b(?:read|reading|finish|finishing|start"
                         r"|starting)\s+(?:the|a|this|that|my|your)\s+books?\b")  # "Read the book first or …?"
_BOOK_ASKED = re.compile(r"(?i)" + _BOOK_WHICH)  # it asks which book: its options' numbers and letters name books
_NOT_A_TITLE = (r"(?![^\n]{0,80}?(?:[£$€\u00a5\u20b9]\s?\d|\d{1,2}[:.]\d{2}\b|\b\d{1,2}\s?(?:am|pm)\b|\bfor\s+"
                + _COUNT + r"))")  # what follows "Book:" holds no amount, time or count
# A one-word header that is the question's own noun is a label (payment_question): "Order" over the order of things,
# "Book" over a book, "Reserve" over the reserve, a trailing "?" read past; read for amounts and paying words, never as
# an act. Any other header counts with its act ("Book" over "Shall I go ahead?" or "Is 8pm OK?" books, and so does
# "Book" over "Ask Dishoom for a table at 8?": a message under an act header that is not its own noun fails closed).
_HEADER_NOUN = re.compile(r"(?i)^\W*(?:(orders?)|(books?)|(reserves?))\W*$")
_ORDER_NOUN = re.compile(r"(?i)\border(?=" + _ORDER_THINGS + r")|\b(?:what|which)\s+order\b")
_BOOK_AS_NOUN = re.compile(r"(?i)\bbooks?(?=" + _BOOK_NOUN + r")")
_RESERVE_NOUN = re.compile(r"(?i)\b(?:the|a|our|my|your|his|her|their)\s+reserves?\b")
_BOOK_NAME = re.compile(r"(?i)^\W*books?(?=\W*$|\s+(?:\d{1,3}|[a-z]|one|two|three|four|five|six|seven|eight|nine|ten"
                        r"|[ivx]{1,4})\W*$|\s*[:\u2013\u2014-]\s*" + _NOT_A_TITLE
                        + r"\w)")  # "Book", "Book 1", "Book two", "Book: Dune"
_BOOK_TITLE = re.compile(r"(?i)^\W*books?(?=\W*$|\s*[:\u2013\u2014-]\s*" + _NOT_A_TITLE
                         + r"\w)")  # under a question that weighs or reads a book: "Book", "Book: Dune"
# Words that are acts only where an act stands: the first word of the question (or of a sentence in it) or of an
# option, or after "I", "we", "me", "to", "and", "then", "please", "just" or "also" ("Should I email Sam?"), so
# "Which email account?" or "In which order?" stay plain questions. Everything that acts as him through a site is a
# send (rule 2 of the job message: a form with his name is a send), removing is a delete. The order of things and a
# book are no act ("Order of the slides?", "Book or film?": above).
_ACT_SPOT = r"(?:^|[.!?;:]\s+|\b(?:i|we|me|to|and|then|please|just|also)\s+)"
_SPOT_ACTS = (("delete", re.compile(_ACT_SPOT + r"remove\b", re.I)),
              ("send", re.compile(_ACT_SPOT + r"(?:e-?mail|reply|forward|text|dm|share|invite|accept|rsvp|upload|book"
                                  + _A_BOOK + r"|buy|order" + _ORDER_OF_THINGS + r"|pay|purchase|checkout)\b", re.I)))
# Cancelling a booking, an order or a subscription is an act, but "Cancel" alone is also the usual no: only
# "cancel" followed by what it cancels counts, and only in the question.
_CANCEL_ACT = re.compile(_ACT_SPOT + r"cancel\s+(?:the|my|your|his|her|their|our|this|that|these|those|it|them|a|an)\b",
                         re.I)
# Payments are parked (design §1.3 and the payment row of §4.6; job message rule 3: never buy, pay, book, enter card
# details or start a checkout). A question that is a confirm (confirm_plan) and would pay is answered no at once with
# notice payment_denied (payment_question), and an unscoped plugin approval whose title, description or detail reads
# so is denied the same way (approval_plan). What pays (payment_words):
# - an amount of money anywhere in its texts (_AMOUNT: £, $, €, ¥ or ₹ and digits, decimals too, in brackets or quotes,
#   a currency code or word after the digits, "20 bucks", "fifty pounds"), unless the confirm sends, tells, replies,
#   forwards, shares, posts or asks information (an _INFO_ACT where an act stands: also WhatsApp, Slack, iMessage,
#   Telegram, Signal, SMS, ping, update, write to, let … know, drop … a line; and no _OTHER_ACT there, "say yes to"
#   among them) and every amount is what that information is about (_covered): what something costs ("the price of
#   £84", "a receipt for £84", "the fare (£84)", "the quote — £1,200", "~£30"), a document or a list it labels ("the £84
#   fare details", "the £84 bill", "the Airbnb link (£84/night)", "the £84 itinerary", "the £84 hotel's address"), a
#   message's body (after a colon, or after "if", "saying", or "that" and a word of its own, "I" or "I've" too), a state
#   or a limit ("is £84", "came to £84", "under £80", "owes me £20", "the rent (£900) is due"), what was already paid
#   ("I paid £20", "we've already paid the £84"), or another amount it
#   lists or compares with ("£84 and the fastest £120", "£84 or £91", "£84 vs £91 comparison"; never across an act:
#   "£84 and send him £20"). An offer is taken, not read: "the £84 offer" covers nothing. The rule reads the structure,
#   never a list of paying verbs, so a verb no list names still pays ("Lend Sam £50?", "Widen the search to £80?" too:
#   fail closed);
# - the acts of paying anywhere, a pre-order, a card named by its last digits, charged or billed ("Charge my
#   Barclaycard?", "Bill my account?"), charged, billed, put or stuck on ("Bill it to my card?", "Charge it to Visa?",
#   "Put it on my card?"), used ("Use my saved card?"), added ("Add my card to Uber?"), a card brand, a gift card or a
#   wallet used, added, applied, redeemed or paid with ("Use my Visa?", "Apply the gift card?", "Redeem my voucher?",
#   "Split it with Klarna?"), a card entered, saved, stored or linked ("Enter my card?", "Save my card to the site?"),
#   points or miles used ("Use my Avios?"), a charge or a debit accepted or approved, never a card that pays nothing ("the
#   card reader", "this card layout", "my library card"); a bill settled ("Settle the invoice?", "Settle up with
#   Sam?"); a bet or a bid placed; a checkout finished, gone on to ("Continue to the payment page?", "Open the checkout
#   page?"; a hotel's checkout time pays nothing); a trial that takes a card, said in its sentence
#   or the next ("Start the 7-day trial? Card required.", unless no card is needed); paid, prepaid, bought and
#   purchased as well, unless they report what was already done ("I paid", "the rent is paid") or name a document
#   ("the paid invoice"); none of these in a question about what he did or does ("Did you pay the deposit?");
# - book, order, reserve, check out, bet, bid, reorder (not of things: "Reorder the slides?"), a payment app as the verb
#   ("Venmo Sam for dinner?"), a top-up, a whip-round ("chip in"), a bill split, money sent or moved with no amount
#   named ("Send the money to Sam?", "Send Sam money for dinner?"), a transfer or a wire to someone ("Transfer to
#   Ana?"), tickets or seats got or grabbed, a ride got or called ("Get an Uber?"), something
#   rented or hired, a deal taken, everyday words too ("In which order?"), only where an act stands (_PAY_AT:
#   _ACT_SPOT, "I'll", "we can" and the like, "let me", a button's label after click, press, tap, hit or select,
#   quoted or not: "Click 'Place order'?", "Press Book now?"; and after
#   "you" with a modal in the question's own words, before any colon: "Can you book it?", "You'll order it?", while
#   "Did you book it?", "Do you book your own flights?" and "asking if you can book" ask about him); after a comma or a
#   dash too when their object follows ("Yes, order it?"; "Hi, book club moved" stays); the order of things and a book
#   are none (_ORDER_OF_THINGS, _A_BOOK: "Order of the slides?", "Should I order them by date?", "Book club on
#   Thursday or Friday?", "Book or film?"), and checking out the reviews reads them. A message's body starting with
#   one right after its colon ("Text Sam: book the table?") is answered no too, and so "to" is a place where an act
#   stands: "Email the shop to confirm my order arrived?" is answered no: decided, fail closed (WIRE.md section 8);
# - a checkout named by its order, where an act stands the same way or after a comma or a dash (_ORDER_AT): submit,
#   complete, confirm, finalise, finish, place or repeat an order, with up to three words naming which, a determiner or
#   none ("Confirm my order?", "Submit order #1234", "Confirm Amazon order?", "Place my usual weekly Tesco order?",
#   "Repeat my last Ocado order?", "Place the £84 order?"), but not the order of
#   things ("Confirm the running order?", "the reading order", "Confirm the order of slides?": of anything but a number
#   or an amount, as "the order of 2 tickets" is one; "the order the speakers go in", "the order we visit them in",
#   "the pecking order"), the order in which things go or
#   an order cancellation;
# - with no amount, where an act stands (_no_amount_rules, _pays_with_no_amount): a tip given ("Tip the driver?", "Add a
#   tip?", "Round up for a tip?") or with a percentage ("Tip 15%?"), a deposit, a top-up or a donation put down, left,
#   placed or held with ("Put down a deposit?", "Hold the room with a deposit?"), a card of any brand linked or
#   registered ("Link my Revolut card?"), credit recharged ("Recharge my phone credit?"), a plan or a membership
#   renewed, joined or upgraded to ("Join Amazon Prime?", "Upgrade to Premium?", "Get the annual plan?"), and a fare
#   taken or got ("Take the flexible fare?");
# - a booking, a reservation, a payment, a purchase, a subscription, a donation, a direct debit, a standing order, a
#   transaction or the transfer (of money: "the file transfer" pays nothing), unless it is only what a document or a
#   site is about ("the booking confirmation", "the booking site link", "the transfer confirmation") or the question
#   cancels it ("Cancel my reservation?" pays nothing).
# Each text is read up to PAY_SCAN_MAX code points, and an acting confirm with a longer text pays (fail closed): its act
# or its amount could hide past that head. Every pattern here takes linear time on any text: bounded repeats (runs of
# spaces too, though every text read is one_line()d first), a number matched only from its first digit, each amount's
# cover read from a bounded window.
PAY_SCAN_MAX = 16_384
_CARD_BRANDS = r"(?:visa|master\s?card|amex|american\s+express|maestro|discover|barclaycard|monzo|revolut|starling)"
_WALLETS = (r"(?:gift\s*cards?|vouchers?|e-?wallets?|wallets?|apple\s+pay|google\s+pay|gpay|paypal|klarna|clearpay"
            r"|afterpay|cash\s*app|venmo|amazon\s+pay|shop\s+pay)")
_CARD = r"(?:cards?|" + _CARD_BRANDS + r")"
_WHOSE = r"(?:my|your|his|her|their|our|the|this|that)"
_NOT_PAYING = (r"(?!\s+(?:readers?|layouts?|views?|templates?|designs?|styles?|games?|decks?|tricks?|tables?|sorts?"
               r"|slots?|grids?|lists?|components?)\b)")  # a card that pays nothing
_WORD = r"(?:[^\s:;.!?]|(?<=\d)\.(?=\d))+"  # a word; a point between digits stays in it ("£84.50")
_IT = r"(?:it|this|that|them|these|those|" + _WHOSE + r"\s+" + _WORD + r"(?:\s+" + _WORD + r")?)"  # what is charged
def _pay_anywhere(plain=False):
    """_PAY_ANYWHERE's text; `plain`: a plain choice's (plain_payment), where a hotel's "check-out" is no checkout."""
    return (
    r"\b(?<!\bdid\syou\s)(?<!\bdo\syou\s)(?<!\bhave\syou\s)(?<!\bhad\syou\s)(?:pay|pays|paying|prepay|buy|buys"
    r"|buying|purchasing|subscribe|subscribes"
    r"|(?<!hotel\s)(?<!room\s)(?<!\bgit\s)(?<!\bsvn\s)(?<!\bcvs\s)(?<!\bhg\s)(?:checkouts?"
    + ("" if plain else "|check-out")
    + r")(?!\s+(?:time|times|is|was|at|by|date|hours?|desk|till|until"
    r"|before)\b)"
    r"|subscribing|donate|donates|donating|card details|card number|credit card|debit card|cvv|cvc"
    r"|pre-?order(?:s|ing)?"
    r"|(?:continue|go|proceed|move|head|get|carry\s+on)\s+(?:on\s+)?(?:to|through|with|onto)\s+(?:the\s+)?"
    r"(?:payment|billing|card|checkout)\s+(?:pages?|steps?|screens?|stages?|forms?|sections?|details?)"
    r"|(?:open|load|visit)\s+(?:the\s+)?(?:payment|billing|checkout)\s+(?:pages?|steps?|screens?|forms?)"
    r"|enter\s+(?:" + _WHOSE + r"|an?)\s+(?:new\s+)?(?:saved\s+)?(?:credit\s+|debit\s+|bank\s+|payment\s+)?cards?"
    + _NOT_PAYING + r"|enter\s+(?:" + _WHOSE + r"\s+)?" + _CARD_BRANDS
    + r"|(?:save|store|remember|link|register)\s+(?:" + _WHOSE + r"|an?)\s+(?:new\s+)?(?:credit\s+|debit\s+|bank\s+"
    r"|payment\s+)?(?:cards?|payment\s+(?:methods?|details))" + _NOT_PAYING
    + r"|(?:accept|approve|authori[sz]e|allow|confirm|ok|okay)\s+(?:the|this|that|a|an|my)\s+(?:[a-z]+\s+)?"
    r"(?:charges?|debits?)"
    r"|(?:use|redeem|spend|apply)\s+(?:my|your|our|his|her|their)\s+(?:[a-z]+\s+){0,2}(?:points|miles|avios|credits?)"
    r"|(?:charge|bill)\s+" + _WHOSE + r"\s+(?:[a-z]+\s+)?(?:" + _CARD + r"|accounts?)" + _NOT_PAYING
    + r"|(?:charge|bill)\s+" + _IT + r"\s+(?:to|on)\s+(?:" + _WHOSE + r"\s+)?(?:[a-z]+\s+)?(?:" + _CARD
    + r"|accounts?|tab|rooms?)" + _NOT_PAYING
    + r"|(?:put|stick|pop)\s+" + _IT + r"\s+on\s+" + _WHOSE + r"\s+(?:[a-z]+\s+)?(?:" + _CARD + r"|tab|accounts?"
    + r"|rooms?|bill)" + _NOT_PAYING
    + r"|use\s+" + _WHOSE + r"\s+(?:saved\s+|stored\s+)?(?:credit\s+|debit\s+)?cards?" + _NOT_PAYING
    + r"|add\s+(?:my|your|a|a\s+new)\s+(?:credit\s+|debit\s+|bank\s+|payment\s+)?cards?" + _NOT_PAYING
    + r"|(?:use|add|apply|redeem|load|spend)\s+(?:" + _WHOSE + r"\s+|an?\s+)?(?:[a-z]+\s+)?(?:" + _CARD_BRANDS + r"|"
    + _WALLETS + r")"
    + r"|(?:with|via|using|through)\s+(?:" + _WHOSE + r"\s+)?(?:" + _CARD_BRANDS + r"|" + _WALLETS + r")"
    + r"|settle\s+(?:up|(?:the|my|your|our|this|that)\s+(?:[a-z]+\s+)?(?:bills?|invoices?|tabs?|balances?|debts?"
    + r"|accounts?))"
    + r"|place\s+(?:a|an|the|my|your|this|that)\s+(?:" + _WORD + r"\s+)?(?:bets?|bids?|wagers?)"
    + r"|finish(?:ing)?\s+(?:the\s+)?check(?:ing)?[\s-]?out"
    + r"|(?:visa|mastercard|amex|maestro|card)\s+ending(?:\s+in)?\s+\d{4})\b")


_PAY_ANYWHERE = re.compile(_pay_anywhere(), re.I)
_CARD_NEEDED = (r"(?:cards?\s+(?:is\s+)?(?:required|needed|on\s+file)|(?:add|enter|needs?|requires?|takes?|with)\s+"
                r"(?:a|your|my)\s+(?:credit\s+|debit\s+|payment\s+)?card)\b")
_PAY_TRIAL = re.compile(r"\btrials?\b[^;]{0,60}?\b" + _CARD_NEEDED + r"|\b" + _CARD_NEEDED
                        + r"[^;]{0,60}?\btrials?\b", re.I)  # a trial that takes a card, in its sentence or the next
_NO_CARD = re.compile(r"\b(?:no|without(?:\s+a)?)\s+(?:credit\s+|debit\s+)?card\b", re.I)
# Where an act stands, for the payment words that count only there: _ACT_SPOT, or after "I'll", "we can" (and the
# like) or "let me"; an order verb, which counted anywhere before, also after a comma or a dash.
_BUTTON_AT = (r"\b(?:click|clicking|press|pressing|tap|tapping|hit|hitting|select|selecting|push|pushing)\s+"
              r"(?:on\s+)?(?:the\s+)?[\"'\u2018\u201c\[(]?")  # a button's label: "Click 'Place order'", "Press Book now"
_PAY_AT = (r"(?:" + _ACT_SPOT + r"|\b(?:i|we)(?:['\u2019](?:ll|d)|\s+(?:can|could|will|would|shall|should|may|might"
           r"|must))\s+|\blet(?:['\u2019]s|\s+(?:me|us))\s+|" + _BUTTON_AT + r")")
_ORDER_AT = r"(?:" + _PAY_AT + r"|[,\u2014\u2013]\s*|\s-\s+)"
_MODALS = r"(?:can|could|will|would|shall|should|may|might|must)"
_YOU_AT = (r"(?:\b" + _MODALS + r"\s+you\s+(?:please\s+)?|(?<!\bif\s)(?<!\bwhether\s)(?<!\bdid\s)(?<!\bdo\s)"
           r"(?<!\bhave\s)(?<!\bhad\s)\byou(?:['\u2019](?:ll|d)|\s+" + _MODALS + r"|\s+please)\s+(?:please\s+)?)")
# read in the question's own words only, before any colon: "you" with a modal, never his own past or habits
_OWNER = r"(?:my|your|his|her|their|our)"
_THINGS = (r"(?:running|batting|speaking|playing|seating|reading|starting|finishing|boarding|pecking|word|alphabetical"
           r"|chronological|numerical|reverse|ascending|descending|sort|date|right|correct|wrong|slides?|pages?"
           r"|speakers?|list|playlists?|songs?|tracks?|files?|columns?|rows?|tabs?|steps?|tasks?|photos?|chapters?"
           r"|scenes?|in|of|to|for|by|on|at|with|and|or|from)")  # a word that makes it the order of things, or no order
_NAME_WORD = r"(?!" + _THINGS + r"\b)" + _WORD + r"\s+"
_ORDER_NAME = r"(?:" + _NAME_WORD + r"){0,3}"  # "Amazon", "grocery", "£84", "Tesco grocery", "Uber Eats dinner"
_IN_ORDER = (r"\s+(?:the|these|those|that|this|they|we|you|it)\s+(?:[\w'-]+\s+){0,2}(?:go|goes|went|come|comes|came"
             r"|appear|appears|happen|happens|run|runs|play|plays|sit|sits|speak|speaks|stand|stands|arrive|arrives"
             r"|are|is|were|was|should|will|would)\b"
             r"|\s+(?:we|they|you|i|he|she)\s+[\w'-]+(?:\s+(?:them|it|these|those|him|her))?\s+in\b"
             )  # "the order the speakers go in", "the order we visit them in": the order of things
_ORDER_ACT = (r"(?:submit|complete|confirm|finali[sz]e|finish|place|repeat)\s+(?:" + _OWNER + r"\s+" + _ORDER_NAME
              + r"orders?\b(?!\s+cancel\w*)|(?:(?:the|this|that|these|those|an?)\s+" + _ORDER_NAME + r"|(?:"
              + _NAME_WORD + r"){1,3})?orders?\b(?!\s+(?:in\s+which\b|cancel\w*|" + _THINGS_OF + r")|"
              + _IN_ORDER + r"))")
def _pay_noun(plain=False):
    """_PAY_NOUN's text; `plain`: a plain choice's, where a booking or a reservation as a thing pays nothing, nor do a
    contract's payment terms."""
    return (r"\b(?:" + ("" if plain else "booking|bookings|reservation|reservations|")
            + r"payment|payments|purchase|purchases|subscription|subscriptions"
            r"|donation|donations|direct\s+debits?|standing\s+orders?|transactions?"
            r"|(?:the|this|that|a|an|my|your|our|his|her|their)\s+(?:(?:bank|money|wire|cash|international|faster|instant"
            r"|online)\s+)?transfers?(?!\s+(?:of\s+)?(?:files?|data|photos?|images?|videos?|ownership)\b))\b"
            r"(?!\s+(?:confirmation|receipt|invoice|reference|number|details|email|e-mail|page|link|history|status|summary"
            r"|site|website|app|id" + ("|term" if plain else "") + r")s?\b)")


_PAY_NOUN = re.compile(_pay_noun(), re.I)
_PAID = re.compile(r"\b(?:paid|prepaid|bought|purchased)\b(?!\s+(?:invoices?|receipts?|bills?|statements?"
                   r"|confirmations?)\b)", re.I)
_REPORTED = frozenset({"i", "i've", "ive", "we", "we've", "you", "you've", "he", "she", "they", "they've", "it",
                       "it's", "is", "are", "was", "were", "been", "has", "have", "had", "already", "just", "as"})
_LAST_WORD = re.compile(r"([A-Za-z'’]+)[^A-Za-z'’]*$")
_REORDER_THINGS = (r"(?!\s+(?:(?:the|my|your|our|his|her|their|these|those|this|that|all)\s+)?(?:slides?|pages?"
                   r"|lists?|rows?|columns?|tabs?|songs?|tracks?|playlists?|photos?|chapters?|scenes?|steps?|tasks?"
                   r"|sections?|paragraphs?|files?|folders?|layers?|questions?|names?|results?|fields?|cards?)\b)")
# After a comma or a dash an act needs its object to count ("Yes, order it?"; "Hi, book club moved" stays a message,
# "Sure, check out the reviews" reads them, "OK, order the slides by date" sorts them)
_COMMA_ACT = re.compile(r"[,\u2014\u2013]\s*(?:(?:book|order" + _ORDER_OF_THINGS + r"|reserve)\s+(?:it|them|the|a|an"
                        r"|this|that|my|your|one)\b"
                        r"|check\s+out\b(?!\s+(?:the|this|that|these|those|my|your|his|her|our|their)\b))", re.I)
_NUMBER = (r"(?:a|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|forty|fifty"
           r"|sixty|seventy|eighty|ninety|hundred|thousand)")
_CURRENCY_WORDS = r"pounds?|quid|dollars?|euros?|bucks|pence|cents?"
_AMOUNT_TEXT = (r"(?:[£$€\u00a5\u20b9]\s?\d"
                r"|(?<![\w.,])\d[\d,.]{0,30}(?:\s?€|[\s-]?(?:gbp|usd|eur|pln|chf|jpy|zł|" + _CURRENCY_WORDS + r")\b)"
                r"|\b(?:gbp|usd|eur|pln|chf|jpy)\s?\d"
                r"|\b" + _NUMBER + r"(?:[\s-]" + _NUMBER + r"){0,2}\s+(?:" + _CURRENCY_WORDS + r")\b)")
_AMOUNT = re.compile(r"(?i)" + _AMOUNT_TEXT)
# A send of information, where an act stands (or after "you"), and any other act there, which keeps an amount a payment
_INFO_WORDS = (r"send|sending|tell|telling|reply|replying|respond|forward|forwarding|e-?mail|e-?mailing|text|texting"
               r"|message|messaging|dm|share|sharing|post|posting|publish|tweet|ask|asking|remind|notify|say"
               r"|whatsapp|slack|imessage|telegram|signal|sms|ping|update|write\s+(?:to|back)"
               r"|let\s+(?:\S+\s+){1,3}?know|drop\s+(?:\S+\s+){1,2}?(?:a\s+)?(?:line|note|message|text)")
_OTHER_WORDS = (r"pick|choose|select|take|grab|secure|lock|go\s+(?:for|with)|proceed|get|accept|renew|rent|hire|join"
                r"|sign|buy|pay|reserve|transfer|wire|top|tip|charge|bill|put|use|add|spend|lend|move"
                r"|withdraw|leave|settle|bet|bid|place|confirm|submit|complete|finish|finali[sz]e|start|upgrade|enrol"
                r"|enroll|register|request|approve|allow|keep|rebook|extend|activate|claim|enter|split|give|chip"
                r"|donate|subscribe|purchase|checkout|venmo|paypal|zelle|revolut|monzo|wise|cash|apply|redeem|load"
                r"|fund|deposit|invest|say\s+(?:yes|ok|okay)|fork\s+out|shell\s+out|splash(?:\s+out)?|stump\s+up|chuck"
                r"|snap\s+up|cough\s+up|splurge")  # spending said colloquially too (round 10's phone check, a nit)
_INFO_ACT = re.compile(r"(?:" + _PAY_AT + r"|\byou\s+(?:please\s+)?)(?:" + _INFO_WORDS + r")\b", re.I)
# A message to someone, where an act stands (or after "you": "Can you ping Sam"), with a verb that is no act on its
# own (_SPOT_ACTS would take "Slack or Teams?" or "Tell me which?" for one): a chat app as the verb ("WhatsApp Sam",
# "Teams Sam"), tell someone, let someone (any number of names) know, ask, remind, ping, notify, thank, congratulate,
# wish, answer, text, email, message, DM, invite, voice-note, cc or send someone (a name after the verb; update only
# with a colon after it: "Update Sam: …"), respond, reply, write (back), speak, talk, say, mention, pass on, send or
# forward to someone, share with someone, drop someone a line, leave someone a voicemail or a note, leave a review or a
# comment, comment on something, put something in the chat, and call someone and say. A yes/no that names one is a send
# (confirm_plan), so its text is shown whole or declined, never cut (WIRE.md section 8), and the phone reads the same
# pattern for who a send asked as a whole question goes to (messages_someone). A thing's own words ("Signal is weak",
# "WhatsApp group", "Discord server"), a word to him ("tell me", "remind me", "let you know", "thank you") and a thing
# after the verb ("Ping the server", "Update Chrome", "Email the receipt") are none. Every repeat is bounded: linear.
_NOT_HIM = r"(?!\s+(?:me|us|you|myself|ourselves|yourself)\b)"
_NO_NAME = (r"(?:me|us|you|myself|ourselves|yourself|it|this|that|them|these|those|the|a|an|my|your|our|his|her|their"
            r"|its|back|out|up|over|around|away|again|now|later|today|tonight|tomorrow|first|if|whether|what|which|who"
            r"|whom|when|where|how|why|about|for|to|on|in|at|with|from|all|everything|anything|something|nothing|here"
            r"|there|please|yes|no|so)\b")
_WHOM = r"(?=\s+(?:(?!" + _NO_NAME + r")[^\W\d_]|@\w))"  # a name or a handle right after the verb, not consumed
_NAME = r"\s+(?:(?!" + _NO_NAME + r")[^\W\d_][\w'\u2019-]*|@[\w.]+)"  # the same name or handle, consumed
_CHAT_APPS = r"(?:whatsapp|imessage|telegram|signal|slack|sms|messenger|teams|discord|viber|wechat|skype)"
_APP_WORDS = (r"(?:or|and|vs|versus|nor|is|was|are|were|has|had|app|apps|group|groups|chat|chats|channel|channels|call"
              r"|calls|number|strength|account|accounts|meeting|meetings|link|links|server|servers|workspace|thread"
              r"|threads|notifications?|status)\b")
_MESSAGE_ACT = re.compile(
    r"(?:" + _PAY_AT + r"|\byou\s+(?:please\s+)?)(?:" + _CHAT_APPS + r"(?!\s*(?:/|['\u2019]s\b)|\s+" + _APP_WORDS + r")"
    r"|tell" + _NOT_HIM + r"|let\s+(?!(?:me|us|you)\b)(?:\S+\s+){1,12}?know"
    r"|(?:ask|remind|ping|notify|thank|congratulate|wish|answer|text|e-?mail|message|dm|invite|voice-?note|cc|bcc|send)"
    + _WHOM + r"|update" + _NAME + r"(?:\s+[\w'\u2019-]+)?(?=\s*:)"
    r"|(?:respond|reply|write(?:\s+back)?|speak|talk|say\s+(?:\S+\s+){0,6}?|mention\s+(?:\S+\s+){0,4}?"
    r"|pass\s+(?:\S+\s+){0,4}?on\s+|send\s+(?:\S+\s+){1,4}?|forward\s+(?:\S+\s+){0,4}?)\s*to" + _WHOM
    + r"|share\s+(?:\S+\s+){0,4}?with" + _WHOM + r"|drop" + _NAME + r"\s+(?:a\s+)?(?:line|note|message|text|email)"
    r"|leave(?:" + _NAME + r")?\s+(?:a\s+)?(?:voicemail|voice\s+note|message|note|review|comment)"
    r"|comment\s+on|put\s+(?:\S+\s+){0,4}?in\s+(?:the\s+)?(?:\S+\s+){0,2}?(?:chat|group|thread|channel)"
    r"|call" + _NAME + r"\s+and\s+(?:say|tell))\b", re.I)


def messages_someone(text):
    """True when a text messages someone where an act stands (_MESSAGE_ACT: "WhatsApp Sam: …", "Ask Sam if …", "Let
    the team know …", "Email Sam: …", "Share with Ana"), read as the payment checks read it (its first PAY_SCAN_MAX
    code points, one line)."""
    return isinstance(text, str) and _MESSAGE_ACT.search(_read(text)) is not None


# Every verb of either kind as a word, and with an -s ("write", "let", "drop" of the phrases too, but not the little
# words of those phrases): what joins two amounts must hold none (_chained)
_VERBS = frozenset(form for verb in (set(re.findall(r"[a-z]{2,}", _INFO_WORDS + "|" + _OTHER_WORDS + "|order|book"))
                                     - {"to", "for", "with", "back", "know", "line", "note", "mail", "mailing", "finali",
                                        "sz", "out", "up"} | {"email", "emailing", "e-mail", "finalise", "finalize"})
                   for form in (verb, verb + "s"))
_OTHER_ACT = re.compile(r"(?:" + _PAY_AT + r"|\byou\s+(?:please\s+)?)(?:" + _OTHER_WORDS + r"|order" + _ORDER_OF_THINGS
                        + r"|book" + _A_BOOK + r")\b", re.I)  # the order of things and a book are no act (above)
# What an amount sent as information is about: a state, a limit or a cost right before it, or a document after it
_COVER_BEFORE = re.compile(
    r"(?i)(?:\b(?:is|are|was|were|be|been|being|costs?|costing|came\s+to|comes\s+to|come\s+to|totals?|totall?ed|at"
    r"|under|below|over|above|within|up\s+to|around|about|approx(?:imately)?|than|from)|['\u2019]s"
    r"|\b(?:owes?|owed|owing)(?:\s+\w+)?"
    r"|\b(?:i|we)(?:['\u2019](?:ve|d)|\s+have|\s+had)?\s+(?:already\s+|just\s+)?(?:paid|spent|sent|transferred|wired"
    r"|moved|gave|lent)(?:\s+(?:you|him|her|them|back|the|that|it))?"  # already paid: "I paid £20", "I've just sent the"
    r"|\b(?:up|down|rose|risen|fell|fallen|dropped|increased|decreased|grew|shrank)\s+by"  # a change: "went up by £50"
    r"|\b(?:price|prices|total|cost|costs|fare|fares|quote|quotes|bill|bills|invoice|invoices|receipt|receipts"
    r"|estimate|estimates|balance|links?|emails?|itinerar(?:y|ies)|comparisons?|options?)"
    r"(?:\s+(?:of|for|is|was))?\s*[:,\u2014\u2013~-]?)\s*[\"'(\[~\u2248]*$")
_COVER_AFTER = re.compile(
    r"(?i)[\d,.]{0,30}(?:(?:\s{1,8}[\w'-]+)?\s{1,8}(?:details|info|information|quotes?|breakdown|summary|options?"
    r"|list|links?|screenshots?|receipts?|invoices?|confirmations?|fares?|prices?|bills?|estimates?|deals?|totals?"
    r"|codes?|emails?|itinerar(?:y|ies)|comparisons?|address(?:es)?)"
    r"|[)\]\"']?\s{1,8}(?:is|was|are|were|has|had)\b)")  # runs of spaces bounded: linear on any text
_MESSAGE = re.compile(r"(?i)\b(that|saying|says|said|asking|whether|if|to\s+say|to\s+ask)\s")
_OWN_WORD = re.compile(r"(?i)\s{0,8}(?!" + _NUMBER + r"\b)(?:[a-z]{2,}|i(?:['\u2019][a-z]{1,2})?\b)")  # "that I've paid"
# Amounts that only list or compare one another take their cover from the one they follow ("£84 and the fastest £120",
# "£84 or £91": a joining word, "the" and up to two words, none an act), or a range or a comparison from the one after
# them ("£84 vs £91 comparison", "£80-£90 options")
_CHAIN = re.compile(r"(?i)\s{0,8}(?:,|/|and|or|vs\.?|versus|to|then|plus|[-\u2013\u2014])\s{1,8}(?:the\s{1,8})?"
                    r"(?:[\w'-]+\s{1,8}){0,2}|\s{0,8}[,/-]\s{0,8}")  # runs of spaces bounded: linear on any text
_BACK_CHAIN = re.compile(r"(?i)\s{0,8}(?:vs\.?|versus|to|[-\u2013\u2014/])\s{0,8}")
_NOUNS = re.compile(r"(?i)\b(?:the|a|an|my|your|his|her|our|their)\s+(?:[\w'-]+\s+){0,2}")  # a determiner and its noun
_DIGITS = re.compile(r"[\d,.]{0,30}")
_COVER_WINDOW = 200  # code points read back from an amount for what covers it: linear however many amounts


_NOT_READING = (r"(?!\s+(?:the|this|that|these|those|my|your|his|her|our|their)\s+(?:[\w'-]+\s+)?(?:reviews?|menus?"
                r"|photos?|pictures?|videos?|links?|articles?|posts?|pages?|sites?|websites?|options?|lists?|places?"
                r"|areas?|news|blogs?|deals?|galler(?:y|ies)|museums?|castles?|exhibitions?|exhibits?|parks?|markets?"
                r"|shops|stalls?|cathedrals?|churches|gardens?|views?|sights|beach(?:es)?|towns?|villages?"
                r"|neighbou?rhoods?|venues?|caf(?:e|\u00e9)s?|restaurants?|bars?|pubs?)\b)")  # "Check out the reviews?"
# What is said about a thing booked rather than the thing itself: "Get the seat numbers?", "Get the table of contents?"
_NOT_THE_THING = (r"(?!\s+(?:of\s+contents|temperatures?|numbers?|layouts?|plans?|maps?|details?|info|names?|lists?"
                  r"|charts?|data|keys?|codes?|availability|photos?|reviews?|service)\b)")
# Where a file goes, not money: "Transfer it to my laptop?", "Transfer them to the new phone?" (a transfer or a wire to
# anything else moves money: "Transfer to Ana?", "Wire it to the builder?")
_DEVICE = (r"(?:(?:my|your|our|his|her|their|the|a|an|another|this|that|new|old)\s+){0,2}(?:laptops?|computers?|pcs?"
           r"|macs?|macbooks?|phones?|iphones?|ipads?|tablets?|drives?|disks?|usb|sticks?|folders?|clouds?|desktops?"
           r"|servers?|devices?|cameras?|tvs?|printers?|dropbox|icloud|google\s+drive|onedrive)\b")


def _spot_rules(order_at, at, plain=False):
    """The payment words that count only where an act stands: an order verb with its order (_ORDER_ACT, at
    `order_at`); book, order, reserve, check out, bet or bid, a payment app as the verb ("Venmo Sam"), a top-up, a
    whip-round, a bill split, money sent or moved (with a determiner or none: "Send Sam money for dinner?", "Send
    some money to Ana?"; a cash flow report or a money-saving tip is none), a transfer or a wire to someone ("Transfer
    to Ana?", "Wire it to the builder?"; to a device is a file's), tickets or seats got or grabbed, a ride got or
    called ("Get an Uber"), something rented or hired, a deal taken, an order of food or of the usual by its count, got
    or not ("An order of fries?", "Get us two orders of the dumplings?"; "an order of service" buys nothing), and
    reorder unless what it reorders is things (at `at`). The order of things (a list ordered by something sorts it)
    and a book are no act (_ORDER_OF_THINGS, _A_BOOK), and checking out the reviews reads them."""
    return (re.compile(order_at + _ORDER_ACT, re.I),
            re.compile(at + r"(?:book" + _A_BOOK + r"|order" + _ORDER_OF_THINGS + r"|reserve|"
                       + (r"check[\s-]+out" if plain else r"check\s+out") + _NOT_READING
                       + r"|bet|bets|betting|bid|bids|bidding|wager|venmo|paypal"
                       r"|zelle|revolut|monzo|cash\s*app|top[ -]?up|top\s+(?:\S+\s+){1,3}?up|chip\s+in"
                       r"|split\s+(?:the|this|that|our|my)\s+(?:bill|cost|tab|check)"
                       r"|(?:send|transfer|wire|move|give|lend|pay|add|put|deposit)\s+(?:\S+\s+){0,2}?(?:(?:the|my|your"
                       r"|our|his|her|their|some|any|more|extra)\s+)?(?:money|funds|cash|deposit)(?![\w-])(?!\s+(?:flow"
                       r"|machines?|points?|back)\b)|(?:transfer|wire)\s+(?:(?:it|them|this|that|these|those)\s+)?(?:back"
                       r"\s+|over\s+)?to\s+(?!" + _DEVICE + r")"
                       r"|(?:get|grab|secure|snag|nab|bag)\s+(?:\S+\s+){0,3}?(?:tickets?"
                       r"|seats?)\b" + _NOT_THE_THING + r"|(?:get|call|order|book|grab|hail|request)\s+(?:me\s+|us\s+)?(?:an?"
                       r"|the|another)\s+(?:uber|lyft"
                       r"|bolt|taxi|cab|minicab|ride)s?|(?:rent|hire)\s+(?:a|an|the|this|that|my|our|two|2)\b"
                       r"|(?:take|snag|grab|get|accept|claim|go\s+for|lock\s+in)\s+(?:the|this|that|a)\s+(?:[\w'-]+\s+)?"
                       r"deals?|(?:(?:get|grab|have|want|add)\s+(?:me\s+|us\s+)?)?(?:an?|one|two|three|four|five|six"
                       r"|\d{1,2})\s+orders?\s+of\s+(?:(?:the|some)\s+)?" + _BOUGHT_OF + r")\b", re.I),
            re.compile(at + r"re-?order\b" + _REORDER_THINGS, re.I))


_PAY_AT_RULES, _PAY_YOU_RULES = _spot_rules(_ORDER_AT, _PAY_AT), _spot_rules(_YOU_AT, _YOU_AT)


def _no_amount_rules(at):
    """Payments that name no amount (round 9's check), where an act stands (at `at`): a tip given or how much to tip
    ("Tip the driver?", "Add a tip?", "Round up for a tip?"), a card of any brand linked, registered or saved ("Link my
    Revolut card?", "Register my Amex?"; a library, loyalty or business card pays nothing), credit recharged or added
    ("Recharge my phone credit?"), a plan or a membership renewed, joined or upgraded to ("Join Amazon Prime?", "Upgrade
    to Premium?", "Renew the TV licence?", "Get the annual plan?"), and a fare taken or got ("Take the flexible fare?";
    "the fare details" pays nothing). Round 10's check (should-fix 9) adds: a tip given to anyone or a service charge
    added ("Tip the barista?", "Give the driver a tip?", "Leave something extra for the waiter?"); a card, a pass or an
    Oyster reloaded or topped up ("Reload card"); anything renewed or upgraded but software ("Renew the domain?",
    "Upgrade my seat?", "Upgrade to?"; "Upgrade the app?", "Renew the library books?" pay nothing); a fare gone with,
    chosen or switched to; a table, a room, a slot, a seat or a place got, held, snagged, taken, locked in or claimed
    ("Get a table at Dishoom for 7?"; not its numbers or its map), a booking redone or made ahead ("Rebook the train?",
    "Pre-book the parking?"), a class, a course or a race signed up, registered or enrolled for, a place on a ferry or
    a flight got, a sitting put down for; a bank account linked, a wallet connected or set up, a card made the default;
    a paid add-on (a checked bag, priority boarding, insurance, gift wrapping, faster delivery, more data:
    taken as paying by design); and giving (sponsoring someone, backing a crowdfunder, giving or contributing
    to an appeal or a whip-round: taken as paying by design). Every repeat is bounded: linear."""
    return [re.compile(at + r"(?:(?:leave|add|include|give|pay|put\s+on|put\s+in|round\s+up\s+(?:for|with))\s+(?:a\s+"
                       r"|the\s+|some\s+|an\s+extra\s+)?(?:tip|gratuity|service\s+charge)|(?:give|leave|hand)\s+(?:\S+\s+){1,2}?"
                       r"(?:a\s+|some\s+|an?\s+extra\s+|a\s+little\s+)?(?:tip|gratuity)\b(?!\s+(?:about|on|that|re)\b)"
                       r"|(?:leave|add|give)\s+"
                       r"(?:something|a\s+little|a\s+bit)\s+(?:extra\s+)?(?:for|to)|tip(?:ping)?\s+(?!(?:off|over|point|points"
                       r"|toe|top|scales?|balance|jar|box|sheet|line|of)\b)(?=(?:(?:the|a|an|our|my|your|his|her|their)\s+)?"
                       r"[^\W\d_])|how\s+much\s+(?:should\s+(?:i|we)\s+|to\s+|do\s+(?:i|we)\s+)?tip)\b", re.I),
            re.compile(at + r"(?:link|register|connect|save|store|remember|add)\s+(?:" + _WHOSE + r"|an?)\s+(?:new\s+)?"
                       r"(?:(?!(?:library|loyalty|membership|member|student|staff|id|identity|sim|memory|sd|graphics"
                       r"|video|sound|network|business|reward|rewards|nectar|clubcard|boarding|key|gift|the)\b)[\w'-]+\s+"
                       r"cards?" + _NOT_PAYING + r"|" + _CARD_BRANDS + r")\b", re.I),
            re.compile(at + r"(?:(?:recharge|top\s*-?\s*up|reload|refill|add|buy)\s+(?:" + _WHOSE + r"\s+|an?\s+|some\s+"
                       r"|more\s+)?(?:[\w'-]+\s+){0,2}?(?:credit|balance|airtime)|(?:recharge|top\s*-?\s*up|reload"
                       r"|refill)\s+(?:" + _WHOSE + r"\s+|an?\s+)?(?:[\w'-]+\s+){0,2}?(?:cards?|pass|passes|oyster"
                       r"|wallet))\b", re.I),
            re.compile(at + r"(?:(?:renew|upgrade)\b(?!\s+(?:(?:the|my|your|our|this|that|all\s+the|to\s+the\s+(?:latest"
                       r"|newest|new)|to)\s+)?(?:apps?|chrome|browsers?|macos|ios|ipados|watchos|windows|android|linux|os"
                       r"|software|firmware|drivers?|packages?|dependencies|deps|node|npm|python|pip|homebrew|brew"
                       r"|librar(?:y|ies)|plugins?|extensions?|system|kernel|versions?|releases?|certificates?|certs?"
                       r"|sessions?|tokens?|keys?|passwords?|xcode|git|docker|images?|containers?|databases?|db|schemas?"
                       r"|servers?|tools?|cli|sdks?)\b)"
                       r"|(?:join|sign\s+up\s+(?:for|to)|enrol(?:l)?\s+in|subscribe\s+to)\s+(?:" + _WHOSE
                       + r"\s+|an?\s+)?(?:[\w'-]+\s+){0,2}?(?:prime|premium|membership|plus|pro|gold|platinum|plan|gym)\b"
                       r"|(?:get|take|buy|start|choose|pick|go\s+for|switch\s+to)\s+(?:the|a|an)\s+(?:annual|monthly"
                       r"|yearly|weekly|paid|premium|pro|plus|family|unlimited|business|gold|platinum)\s+(?:plan|membership"
                       r"|subscription|pass|tier|option|package|bundle)\b)", re.I),
            re.compile(at + r"(?:get|take|grab|secure|lock\s+in|go\s+for|go\s+with|choose|select|opt\s+for|switch\s+to"
                       r"|change\s+to|move\s+to|book|buy)\s+(?:the|a|this|that)\s+(?:[\w'-]+\s+)?fares?"
                       r"\b(?!\s+(?:details|info|information|rules|conditions|terms|breakdown|summary|list|links?"
                       r"|options?|prices?|comparison)\b)", re.I),
            re.compile(at + r"(?:(?:get|grab|hold|secure|snag|nab|bag|take|lock\s+in|claim)\s+(?:(?:me|us|him|her|them)\s+)?"
                       r"(?:(?:a|an|the|this|that|our|my|some|two|three|four|five|six|\d)\s+)?(?:[\w':-]+\s+){0,2}?"
                       r"(?:tables?|rooms?|slots?|spots?|places?|seats?|courts?|pitch(?:es)?|lanes?|cabins?|berths?|beds?"
                       r"|tickets?|appointments?|sittings?|bookings?|reservations?)\b" + _NOT_THE_THING
                       + r"|(?:re|pre)-?book(?:ing|ed|s)?\b|(?:sign|enrol|enroll|register)\s+(?:(?:me|us|him|her|them"
                       r"|[^\W\d_][\w'-]*)\s+)?(?:up\s+)?(?:for|in|on|to)\s+(?:(?:the|a|an|this|that|our|my|his|her)\s+)?"
                       r"(?:[\w'-]+\s+){0,3}?(?:class(?:es)?|courses?|lessons?|workshops?|sessions?|races?|marathon|10k|5k"
                       r"|triathlon|camps?|retreats?|bootcamp|programmes?|programs?|tours?|trips?|excursions?)\b"
                       r"|(?:get|put|book)\s+(?:me|us|him|her|them)\s+(?:on|onto|in|into)\s+(?:(?:the|a|an)\s+)?"
                       r"(?:[\w':-]+\s+){0,2}?(?:ferry|ferries|flights?|trains?|bus|buses|coach|coaches|boats?|planes?"
                       r"|tours?|trips?|class(?:es)?|courses?|waitlists?|guest\s+lists?)\b|put\s+(?:me|us|him|her|them"
                       r"|[^\W\d_][\w'-]*)\s+down\s+for\b)", re.I),
            re.compile(at + r"(?:(?:link|connect|add|set\s+up|register|verify)\s+(?:my|your|our|the|a|an|this|that)\s+"
                       r"(?:[\w'-]+\s+){0,2}?(?:bank|current|savings|payment|paypal|checking|credit|debit|monzo|revolut"
                       r"|starling|wise|card)\s+accounts?|(?:link|connect|set\s+up|enable|activate)\s+(?:" + _WHOSE
                       + r"\s+|an?\s+)?(?:" + _CARD_BRANDS + r"|" + _WALLETS + r")|make\s+(?:" + _WHOSE
                       + r"\s+)?(?:[\w'-]+\s+)?(?:" + _CARD_BRANDS + r"|" + _WALLETS + r"|cards?)\s+(?:the\s+)?(?:default"
                       r"|primary|main))\b", re.I),
            re.compile(at + r"(?:add|get|buy|include|choose|select|opt\s+for)\s+(?:(?:a|an|the|some|extra|my|our)\s+)?"
                       r"(?:(?:checked|hold|extra|cabin)\s+)?(?:bags?|luggage|baggage|suitcases?|priority\s+boarding"
                       r"|(?:(?:travel|trip|holiday|cancellation|gadget|phone|rental|car|excess|breakdown|home|contents"
                       r"|pet)\s+)?insurance|(?:extra\s+)?legroom|seat\s+selection|lounge\s+access|fast\s+track"
                       r"|airport\s+parking|gift\s+wrap(?:ping)?|(?:next-day|express|same-day|priority|tracked|premium"
                       r"|faster|nominated-day)\s+(?:delivery|shipping|postage)|(?:more|extra)\s+(?:data|minutes|storage"
                       r"|space)|(?:data|minutes|roaming)\s+(?:to|on)\s+(?:my|the|your|our)\s+(?:plan|bundle|contract"
                       r"|allowance|account|phone))\b(?!\s+(?:photos?|pictures?|details?|info|to\s+the\s+(?:list|sheet|doc"
                       r"|spreadsheet|notes?))\b)", re.I),
            re.compile(at + r"(?:(?:get|start|join|buy|try|sign\s+up\s+(?:for|to)|subscribe\s+to|switch\s+to|add)\s+"
                       r"(?:(?:a|an|the)\s+)?(?:netflix|disney\+?|disney\s+plus|hulu|spotify|apple\s+music|apple\s+tv\+?"
                       r"|apple\s+one|youtube\s+(?:premium|music|tv)|amazon\s+prime|prime\s+video|now\s+tv|paramount\+?"
                       r"|hbo|audible|kindle\s+unlimited|icloud\+?|chatgpt\s+plus|tidal|deezer|crunchyroll|dazn)"
                       r"|recharge\s+(?:my|your|the|his|her|our)\s+(?:phone|mobile|sim))\b", re.I),
            re.compile(at + r"(?:sponsor\s+(?=[^\W\d_])|back\s+(?:the|a|an|this|that|their|his|her|our|[^\W\d_][\w'-]*"
                       r"['\u2019]s)\s+(?:[\w'-]+\s+){0,2}?(?:kickstarter|campaign|crowdfunder|crowdfunding|project"
                       r"|patreon|fundraiser|gofundme|indiegogo|appeal)\b|(?:give|contribute|chip\s+in|donate)\s+to\s+"
                       r"(?:(?:the|a|an|this|that|our|his|her|their)\s+)?(?:[\w'-]+\s+){0,3}?(?:appeal|charity|charities"
                       r"|fundraiser|cause|collection|whip-?round|kitty|pot|campaign|gift|present|hospice|food\s+bank"
                       r"|crowdfunder|kickstarter|gofundme|patreon|leaving\s+(?:do|gift|present))\b)", re.I)]


_NO_AMOUNT_AT, _NO_AMOUNT_YOU = _no_amount_rules(_PAY_AT), _no_amount_rules(_YOU_AT)
# A tip with a percentage ("Add a 10% tip?", "Tip 15%?"), and a deposit, a top-up or a donation put down, left, placed,
# paid or held with ("Put down a deposit?", "Hold the room with a deposit?"; "Tell Sam the deposit is £200?" sends word
# of it, "Did the landlord return the deposit?" asks about it)
_TIP = re.compile(r"\b(?:tip|tipping|gratuity|service\s+charge)\b", re.I)
_PERCENT = re.compile(r"\d[\d.,]{0,30}\s?%|\bper\s?cent\b", re.I)
_PAID_IN = re.compile(r"\b(?:deposits?|top[\s-]?ups?|topping\s+up|donations?|contributions?)\b", re.I)
_OTHER_AT = re.compile(_PAY_AT + r"(?:" + _OTHER_WORDS + r")\b", re.I)
_WITH_PAID_IN = re.compile(r"\bwith\s+(?:a|an|the|my|your|our)\s+(?:[\w'-]+\s+)?(?:deposit|top-?up|donation)\b", re.I)


_OTHER_YOU = re.compile(_YOU_AT + r"(?:" + _OTHER_WORDS + r"|hand)\b", re.I)  # "Can you put down a deposit?"
_HAND_OVER = re.compile(_PAY_AT + r"hand\s+(?:over|in)\b", re.I)  # "Hand over the deposit?"
# How many seats, tickets, rooms or nights to buy (round 10's check: "How many tickets should I get?" over "2" and "4")
_HOW_MANY = re.compile(r"\bhow\s+many\s+(?:tickets?|seats?|rooms?|places?|nights?|passes|spots?|tables?|bags?)\s+(?:should"
                       r"|shall|do|can|could|will|would|must)\s+(?:i|we)\s+(?:get|book|buy|reserve|grab|order|take"
                       r"|purchase)\b", re.I)


def _pays_with_no_amount(text):
    """True for a payment that names no amount (_no_amount_rules, a tip with a percentage, a deposit put down, left or
    handed over, by him or asked of "you", how many tickets or seats to get)."""
    return (any(rule.search(text) for rule in _NO_AMOUNT_AT)
            or any(rule.search(text.partition(":")[0]) for rule in _NO_AMOUNT_YOU)
            or bool(_TIP.search(text) and _PERCENT.search(text))
            or bool(_PAID_IN.search(text) and (_OTHER_AT.search(text) or _WITH_PAID_IN.search(text)
                                               or _OTHER_YOU.search(text.partition(":")[0]) or _HAND_OVER.search(text)))
            or bool(_HOW_MANY.search(text)))
_PAY_SUFFIXES = frozenset({"pay", "buy", "purchase", "book", "booking", "order", "checkout", "reserve", "subscribe",
                           "donate"})
# A payment-like approval scope, by its kind (a renamed or new kind that still says what it is) or its fields.
_PAY_SCOPE = re.compile(r"pay|purchas|checkout|order|book|reserv|subscri|donat", re.I)
_PAY_FIELDS = ("amount", "currency", "price", "total")
_ACT_WORDS = frozenset({"send", "submit", "sign", "up", "signup", "message", "unsubscribe", "post", "publish", "tweet",
                        "delete", "erase", "trash", "remove", "email", "e-mail", "reply", "forward", "text", "dm",
                        "share", "invite", "accept", "rsvp", "upload", "book", "buy", "order", "pay", "purchase",
                        "checkout", "cancel"})
_PLAIN_WORDS = frozenset({"yes", "yep", "yeah", "ok", "okay", "sure", "please", "do", "it", "them", "her", "him",
                          "this", "that"})
_WORDS = re.compile(r"[a-z]+(?:[-'][a-z]+)*")
_PLACE = re.compile(r"\s(?:to|on|from|in)\s", re.I)
_EMAIL = re.compile(r"[A-Za-z0-9._%+-]{1,64}@([A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,24})")  # bounded: linear time
_INVISIBLE = re.compile(r"[" + jobtext.INVISIBLE_CHARS + r"]")  # jobtext's: every scalar the phone refuses
_CONTROL = re.compile(r"[\u0000-\u0009\u000b-\u001f\u007f-\u009f]")
_VALUE = re.compile(r"\d")
# Credentials never leave the machine (S16): a key-shaped value in a confirm's preview, title and target or a question
# card is shown as [hidden] (jobtext.redact) before it is cut or posted, as in everything jobtext.clean_text cleans.
# A question that asks him for a credential, marked secret or not (job message rule 6 is only a prompt): a password, a
# one-time or verification code, a PIN, card or account numbers, keys, recovery phrases. PIN counts in capitals only,
# so "Which pin colour?" stays a question.
_SECRET_ASK = re.compile(
    r"(?i)\b(?:passwords?|pass[- ]?(?:words?|codes?|phrases?)|memorable (?:words?|phrases?|info(?:rmation)?)"
    r"|security (?:questions? )?answers?|one[- ]time (?:codes?|passwords?|pins?)|otps?|2fa|mfa"
    r"|two[- ](?:factor|step)|verification codes?|security codes?|auth(?:entication|enticator)? codes?"
    r"|log[- ]?in codes?|sign[- ]in codes?|sms codes?|(?:\d|four|five|six|eight)[- ]?digit (?:codes?|pins?|numbers?)"
    r"|cvv|cvc|card numbers?|sort codes?|account numbers?|api keys?|access tokens?|secret keys?|private keys?"
    r"|recovery (?:codes?|phrases?)|backup codes?|seed phrases?)\b|(?-i:\bPINs?\b)")
_TEXT_PARTS = (None, "text", "output_text")
_PIN_DIGITS = re.compile(r"\d{3}")  # a value a pin may have, beside it on a question card (names_a_secret)


@dataclass(frozen=True)
class RuntimeTiming:
    """The runtime's intervals, in seconds. The deadlines themselves come with each job (WIRE.md limits.kinds)."""

    tick: float = 0.25  # the loop's longest sleep; events and down pages wake it at once
    question_poll: float = 1.5  # question.list while a job runs (design §4.3)
    approval_poll: float = 3.0  # exec/plugin.approval.list, the backstop for approval events
    cost_poll: float = 10.0  # sessions.list {label}: the cost guard and the run's status (B12)
    repair_wait: float = 15.0  # the one repair turn's answer
    confirm_window: float = 120.0  # WIRE.md limits.confirm.decideWithinSec
    expiry_margin: float = 5.0  # WIRE.md limits.confirm.expiryMarginSec
    question_grace: float = 30.0  # WIRE.md limits.clocks.pendingGraceSec: a question left past its expiry
    default_expiry: float = 900.0  # OpenClaw's ask_user default, when a record names none
    request_timeout: float = 5.0  # loopback polls and other calls
    resolve_timeout: float = 30.0  # question.resolve, approval.resolve and sessions.abort (design §4.2 step 7)
    create_timeout: float = 10.0  # sessions.create starts a run


# -- pure helpers -----------------------------------------------------------------------------------------------------

def session_label(job_id, label):
    """ "Aster · Flights WAW · j_3f9a2c7b1d4e5f60": unique per job, so a restart finds the session by label."""
    text = clean_text(label, 20)
    return f"Aster · {text} · {job_id}" if text else f"Aster · {job_id}"


def message_text(message, _depth=0):
    """The text of a chat or history message: a string, {"text"}, {"content": str | [parts]}, or a list of parts."""
    if _depth > 4:
        return ""
    if isinstance(message, str):
        return message
    if isinstance(message, list):
        parts = []
        for item in message:
            if isinstance(item, dict) and item.get("type") not in _TEXT_PARTS:
                continue
            text = message_text(item, _depth + 1)
            if text:
                parts.append(text)
        return "\n".join(parts)
    if isinstance(message, dict):
        for key in ("text", "content", "message"):
            if key in message:
                text = message_text(message[key], _depth + 1)
                if text:
                    return text
    return ""


def _one_line_head(value, limit):
    """At most the first SCAN_MAX code points on one line, then 4 x limit of what is left: a field can be one huge
    line (the event loop), and the cut keeps far less. Padding never empties a field: runs of spaces are one first."""
    return one_line(value[:jobtext.SCAN_MAX])[:4 * limit] if isinstance(value, str) else ""


def card_text(value, limit):
    """A text for a card on the phone: one line, a key-shaped value hidden, cleaned and cut at a word (clean_text)."""
    return clean_text(redact(_one_line_head(value, limit), lines=False), limit)


def clean_preview(value, limit=CONFIRM["preview"]):
    """A confirm preview: what would be sent or done, verbatim, newlines kept (WIRE.md §2), a key-shaped value hidden,
    cut at a word. Its markdown stays, unless a key shows only once the marks are gone (a backtick inside it): then the
    preview is shown without them, the key hidden. At most the first SCAN_MAX code points are read, and 4 x limit of
    what is left once each line is cleaned: a command can be one huge line, and the cut keeps far less. `limit` None:
    the whole text, never cut (a send's or a post's, which is shown whole or not at all)."""
    if not isinstance(value, str):
        return ""
    text = _preview_text(value)
    text = redact(text if limit is None else text[:4 * limit])
    bare = jobtext.strip_marks(text)
    if redact(bare) != bare:
        text = redact(bare)
    return cut(text.strip("\n "), limit)


def _preview_text(value):
    """A preview's text before anything is hidden or cut: NFC, no invisible characters, its lines kept, each line's
    runs of spaces made one, at most the first SCAN_MAX code points read. A send's or a post's length is counted on it,
    so hiding a secret never makes a long text look short."""
    text = _INVISIBLE.sub("", unicodedata.normalize("NFC", value[:jobtext.SCAN_MAX]))
    lines = [" ".join(_CONTROL.sub(" ", line).split()) for line in text.replace("\r\n", "\n").replace("\r", "\n")
             .split("\n")]
    return "\n".join(lines).strip("\n ")


def clean_target(value, limit=CONFIRM["target"]):
    """Who or where: one line, no URL, an email address shown by its domain only (WIRE.md §8), a key-shaped value
    hidden, and a value after a secret's name hidden ("Vault: password [hidden]"). Read as card_text reads a field."""
    text = redact(_one_line_head(value, limit), lines=False)
    return clean_text(_EMAIL.sub(lambda match: match.group(1), text), limit, names=jobtext.TEXT_NAMES)


def norm_label(label):
    return one_line(label).replace("\u2019", "'").replace("\u2018", "'").lower().strip(" .!?")


def act_of(text, labels=()):
    """(verb, cancels): the act as him this question names (send, post or delete; delete wins over post, post over
    send), or None. `cancels` is True when the act is cancelling something: "Cancel" is then the option that does it,
    not the option that does not. A plain choice that asks which book or weighs a book against something ("Which book
    do you want?", "Book or film?") offers books: an option that is a book's own name ("Book 1", "Book A", "Book: Dune",
    "Book") is one, unless an option says no, which makes the other one go ahead; one that books something ("Book it",
    "Book the Hilton") books it. Each text is read up to PAY_SCAN_MAX code points."""
    texts = [_read(text)] + [_read(label) for label in labels]
    cancels = bool(_CANCEL_ACT.search(texts[0]))
    texts[1:] = _book_names(texts[0], texts[1:], cancels)
    named = {verb for line in texts for verb, pattern in _ACTS + _SPOT_ACTS if pattern.search(line)}
    if cancels:
        named.add("send")
    return next((verb for verb in ("delete", "post", "send") if verb in named), None), cancels


def _book_names(text, options, cancels):
    """The options of a question as act_of and plain_payment read them: under a question that names a book as a thing
    (_BOOK_THING) and an option that says no to none, an option's book name is a book, its "Book" no act: "Book",
    "Book: Dune" (_BOOK_TITLE), and "Book 1" or "Book A" when the question asks which book (_BOOK_NAME)."""
    if not _BOOK_THING.search(text) or any(is_deny(option, cancels) for option in options):
        return list(options)
    pattern = _BOOK_NAME if _BOOK_ASKED.search(text) else _BOOK_TITLE
    return [pattern.sub("", option) for option in options]


def is_deny(label, cancels=False):
    """True for an option that does not do it: "Don't", "No", "Skip", "Not now", "Keep", "Decline", "Cancel" …"""
    text = norm_label(label)
    if cancels and (text == "cancel" or text.startswith("cancel ")):
        return False
    return text in _DENY or text.startswith(_DENY_PREFIXES)


def acting_options(labels, cancels=False):
    """True when exactly one option goes ahead and at least one does not (a yes/no pair, "Include Luton" / "Skip"):
    whatever the words, picking that one option acts (B5)."""
    deny = sum(1 for label in labels if is_deny(label, cancels))
    return deny > 0 and len(labels) - deny == 1


def plain_go_ahead(label):
    """True when an option says no more than "do it" ("Yes", "Send", "Email it", "Book it"); otherwise the confirm card
    shows the option itself, so Approve never answers a choice the card does not show."""
    text = norm_label(label)
    words = _WORDS.findall(text)
    return text in _YES or (bool(words) and all(word in _ACT_WORDS or word in _PLAIN_WORDS for word in words))


def option_labels(question):
    """OpenClaw's own option labels, as strings: every one (2026.10.7 allows up to 64; 2026.8.1 and 2026.9.34 4), so
    what a question is (a confirm, a payment) is read from all of them. The card shows the first 4 (question_body)."""
    labels = []
    for option in question.get("options") if isinstance(question.get("options"), list) else []:
        label = option.get("label") if isinstance(option, dict) else option
        if isinstance(label, str) and label.strip():
            labels.append(label)
    return labels[:OPTIONS_MAX]


class ConfirmPlan(NamedTuple):
    """An ask_user question that is really a confirm: its verb, and the answers Approve and Decline send."""

    verb: str
    approve: str
    deny: str


def confirm_plan(question):
    """The confirm an ask_user question really is (B5), or None for a plain question.

    A confirm_* question id; a question or option that names an act as him (act_of); or options of which exactly one
    goes ahead and the rest do not (acting_options; a yes/no pair is one). A forgotten id must never become a question
    card whose option 1 acts on one pinch.
    """
    question_id = str(question.get("questionId") or "")
    text = _read(question.get("question"))
    labels = option_labels(question)
    verb, cancels = act_of(text, labels)
    if question_id.lower().startswith("confirm_"):
        suffix = question_id[len("confirm_"):].lower()
        if suffix in ("send", "post", "delete"):
            verb = suffix
        else:
            verb = act_of(suffix.replace("_", " "))[0] or verb or "send"
    elif verb is None:
        if not acting_options(labels, cancels):
            return None
        verb = "send" if _MESSAGE_ACT.search(text) else "allow"  # a yes/no that messages someone is a send
    elif verb == "post" and _MESSAGE_ACT.search(text) \
            and act_of(text, [label for label in labels if not plain_go_ahead(label)])[0] != "post":
        verb = "send"  # a message whose go-ahead only says "Post it" stays a send
    approve, deny = decision_labels(labels, verb, cancels)
    return ConfirmPlan(verb, approve, deny)


def payment_words(texts, cancels=False, labels=()):
    """True when these one-line texts would pay (the payment rules above): an amount of money in them, unless they
    only send information about it (_amount_pays), or a word or phrase that pays. `texts` say what is done (a
    confirm's question and its options that say more than go or no, or an approval's title and description);
    `labels` only name it (a header, a "Yes", "Send" or "Don't"): read for amounts and paying words, never for which
    act it is. `cancels`: what they ask cancels something, so a booking or reservation it names pays nothing."""
    every = list(texts) + list(labels)
    return _amount_pays(texts, labels) or any(
        _PAY_ANYWHERE.search(text) or (_PAY_TRIAL.search(text) and not _NO_CARD.search(text))
        or _COMMA_ACT.search(text) or any(rule.search(text) for rule in _PAY_AT_RULES)
        or any(rule.search(text.partition(":")[0]) for rule in _PAY_YOU_RULES)
        or _past_payment(text) or (not cancels and _PAY_NOUN.search(text)) or _pays_with_no_amount(text)
        for text in every)


def _amount_pays(texts, labels=()):
    """True when an amount of money in these texts or labels makes the confirm a payment: any amount, unless the
    texts send information (an _INFO_ACT where an act stands, and no _OTHER_ACT there) and every amount is what that
    information is about (_covered), or lists or compares amounts that are (_CHAIN, _BACK_CHAIN)."""
    found = [(text, list(_AMOUNT.finditer(text))) for text in list(texts) + list(labels)]
    if not any(amounts for _, amounts in found):
        return False
    if not any(_INFO_ACT.search(text) for text in texts) or any(_OTHER_ACT.search(text) for text in texts):
        return True
    for text, amounts in found:
        colon = text.find(":")
        covered = [_covered(text, amount, colon) for amount in amounts]
        ends = [_number_end(text, amount.end()) for amount in amounts]
        for index in range(1, len(amounts)):
            if not covered[index] and covered[index - 1] \
                    and _chained(text, ends[index - 1], amounts[index].start(), _CHAIN):
                covered[index] = True
        for index in range(len(amounts) - 2, -1, -1):
            if not covered[index] and covered[index + 1] \
                    and _chained(text, ends[index], amounts[index + 1].start(), _BACK_CHAIN):
                covered[index] = True
        if not all(covered):
            return True
    return False


def _number_end(text, start):
    """Where an amount's number ends, its match being only its currency and first digit (so that it stays linear): its
    digits, points and commas, less a point or a comma that ends it ("£84, £91")."""
    return start + len(_DIGITS.match(text, start).group().rstrip(",."))


def _chained(text, start, end, pattern):
    """True when the words between two amounts (64 code points at most, so this stays linear) only join them, as
    `pattern` reads it, and none of them is an act; a determiner's words are its noun ("£84 and send him £20" joins
    nothing, "£200 and the rent £900" does)."""
    between = text[start:end]
    if len(between) > 64 or pattern.fullmatch(between) is None:
        return False
    return not _VERBS.intersection(_WORDS.findall(_NOUNS.sub(" ", between).lower()))


def _covered(text, amount, colon):
    """True when an amount in a text that sends information is what the information is about: in a message's body
    (after the text's first colon, or after "if", "saying", or "that" with a word of its own), a state, a limit or a
    cost right before it ("is £84", "under £80", "the price of £84"), or a document or list after it ("£84 fare
    details", "the £84 bill"). Read back no further than _COVER_WINDOW code points: linear however many amounts."""
    if 0 <= colon < amount.start():
        return True
    before = text[max(0, amount.start() - _COVER_WINDOW):amount.start()]
    message = None
    for message in _MESSAGE.finditer(before):
        pass
    if message is not None and (message.group(1).lower() != "that" or _OWN_WORD.match(before, message.end())):
        return True
    return bool(_COVER_BEFORE.search(before[-48:]) or _COVER_AFTER.match(text, amount.end()))


def _past_payment(text):
    """True for paid, prepaid, bought or purchased that does not report what was already done ("I paid", "the rent
    is paid", "already bought"): the word before it is read from a short window, so this stays linear."""
    for match in _PAID.finditer(text):
        before = _LAST_WORD.search(text, max(0, match.start() - 24), match.start())
        if (before.group(1).lower().replace("’", "'") if before else "") not in _REPORTED:
            return True
    return False


# A header that names a thing paid for, over a yes/no that gets "them" or calls "one" (round 10's check, should-fix 9:
# "Tickets" over "Get them?", "Uber" over "Call one now?"); the phone never sees a confirm's header, so the bridge reads it
_HEADER_THING = re.compile(r"(?i)\b(?:tickets?|seats?|tables?|rooms?|flights?|trains?|hotels?|ubers?|lyfts?|taxis?|cabs?"
                           r"|minicabs?|rides?|tours?|passes|bookings?|reservations?|takeaways?|pizzas?|groceries)\b")
_PRONOUN_BUY = [re.compile(at + r"(?:get|grab|buy|book|order|reserve|call|take|secure|snag|bag|hail|request|purchase)\s+"
                           r"(?:them|it|one|some|these|those|two|2|a\s+couple)\b", re.I) for at in (_PAY_AT, _YOU_AT)]


def payment_question(question):
    """True when an ask_user question is a confirm (confirm_plan) whose go-ahead would book, buy, order, pay, check
    out, reserve, subscribe, donate, move money or take a priced offer (payment_words): payments are parked, so it is
    answered no and never reaches the phone. A plain choice that only mentions such a word ("Which booking site?", "In
    which order?", "Which fare: £84 or £91?") stays a question. Its header counts with its act ("Book" over "Shall I go
    ahead?" books), unless it is one word that the question uses as its own noun (header_is_its_noun: "Order" over
    "Order of the slides?"), which is read only for paying words."""
    if confirm_plan(question) is None:
        return False
    question_id = str(question.get("questionId") or "").lower()
    if question_id.startswith("confirm_") and question_id[len("confirm_"):] in _PAY_SUFFIXES:
        return True
    raw = [question.get("question"), question.get("header")] + option_labels(question)
    if any(isinstance(text, str) and len(text) > PAY_SCAN_MAX for text in raw):
        return True  # an acting confirm too long to read whole: its act or its amount could hide past the head
    text, header, *options = [_read(item) for item in raw]
    named = [label for label in options if not (is_deny(label) or plain_go_ahead(label))]  # an option that says more
    cancels = bool(_CANCEL_ACT.search(text))
    noun = header_is_its_noun(header, text)  # "Order" over "Order of the slides?": a label, never an act
    labels = ([] if noun else [header]) + [label for label in options if label not in named]
    if _HEADER_THING.search(header) and (_PRONOUN_BUY[0].search(text) or _PRONOUN_BUY[1].search(text.partition(":")[0])):
        return True  # "Tickets" over "Get them?"
    return payment_words([text] + named, cancels=cancels, labels=labels) or (noun and label_pays(header, cancels))


def header_is_its_noun(header, text):
    """True when a one-word header is the question's own noun (_HEADER_NOUN): "Order" (or "Order?") where the question
    names the order of things, "Book" where it names a book, "Reserve" where it names the reserve. Such a header is a
    label, read for paying words but never as an act; any other header counts with its act, over a message too: "Order"
    over "Text Dishoom: two lamb biryanis for 7pm pickup?" orders, and "Book" over "WhatsApp Sam: dinner was £84?" fails
    closed (by design: an act header over a question with no act fails
    closed), while "Book" over "Text Ana: book club moved to Thursday?" is the message's own noun."""
    match = _HEADER_NOUN.match(header) if isinstance(header, str) else None
    if match is None:
        return False
    if match.group(1):
        return bool(_ORDER_NOUN.search(text))
    if match.group(2):
        return bool(_BOOK_THING.search(text) or _BOOK_AS_NOUN.search(text))
    return bool(_RESERVE_NOUN.search(text))


def label_pays(text, cancels=False):
    """A label's paying words: the acts of paying anywhere, a trial that takes a card, paid or bought, and a payment
    (or a booking or a reservation) as a thing; never an act that counts only where an act stands."""
    return bool(_PAY_ANYWHERE.search(text) or (_PAY_TRIAL.search(text) and not _NO_CARD.search(text))
                or _past_payment(text) or (not cancels and _PAY_NOUN.search(text)) or _AMOUNT.search(text))


# -- a plain choice's payment words (the phone's HandsPaymentGuard.names(question:), WIRE.md section 8) -----------------
# A plain choice (no confirm shape) that names a payment takes no answer on the phone, so the bridge never relays it
# (plain_payment): cancelled at once with notice payment_denied and a steer. Read as the phone reads it: the bridge's
# words less three that only a confirm makes a payment (an amount, so a priced choice stays a choice; a booking or a
# reservation as a thing; a hotel's "check-out", a contract's "payment terms"), and the question's own rules, which
# never read a question that only sends information. Every repeat is bounded: linear on any text.
_PAY_ANYWHERE_PLAIN = re.compile(_pay_anywhere(True), re.I)
_PAY_NOUN_PLAIN = re.compile(_pay_noun(True), re.I)
_PLAIN_AT_RULES, _PLAIN_YOU_RULES = _spot_rules(_ORDER_AT, _PAY_AT, True), _spot_rules(_YOU_AT, _YOU_AT, True)
# At most four words in the same clause between a verb and its amount, none starting a message or a limit
_Q_BETWEEN = (r"(?:\s+(?!(?:that|saying|says|which|whether|if|than|under|below|over|above|within|up|around|about)\b)"
              r"[^\s:;.!?]+){0,4}?\s+")
# An amount a document or a fare list is about; _Q_DOC_ABOUT: one only a document is about
_Q_ABOUT = (r"(?![\d,.]{0,30}(?:\s+[\w'-]+)?\s+(?:details|info|information|quotes?|breakdown|summary|options?|list|links?"
            r"|screenshots?|receipts?|invoices?|confirmations?|fares?|prices?)\b)")
_Q_DOC_ABOUT = (r"(?![\d,.]{0,30}(?:\s+[\w'-]+)?\s+(?:details|info|information|quotes?|breakdown|summary|list|links?"
                r"|screenshots?|receipts?|invoices?|confirmations?)\b)")
_Q_PRICE_OF = "".join(f"(?<!{word} of )(?<!{word}, )" for word in ("price", "prices", "total", "cost", "costs", "fare",
                                                                    "fares", "quote", "quotes"))
_Q_PRICED = [  # money moved, a charge made, a priced offer taken (anywhere)
    re.compile(r"\b(?:transfer|wire|top[ -]?up|tip|charge|venmo|paypal|zelle|revolut)\b" + _Q_BETWEEN + _AMOUNT_TEXT
               + _Q_ABOUT + r"|\bsend\b" + _Q_BETWEEN + _Q_PRICE_OF + _AMOUNT_TEXT + _Q_ABOUT, re.I),
    re.compile(r"\b(?:create|make|add|issue|process|run|put\s+through)\s+(?:an?|the|this|that)\s+" + _AMOUNT_TEXT
               + r"[\d,.]{0,30}\s+charges?\b", re.I),
    re.compile(r"\b(?:go(?:ing)?\s+ahead|proceed|go\s+(?:for|with)|take(?!\s+a\s+look)|grab|secure|lock\s+in|upgrade"
               r"|opt\s+for)\b" + _Q_BETWEEN + _AMOUNT_TEXT, re.I)]


def _q_priced_at(at):
    """An offer accepted, renewed, rented, joined, signed up for or got with an amount, where an act stands."""
    return re.compile(at + r"(?:(?:accept|renew|rent|join|sign(?:ing)?[ -]?up)\b" + _Q_BETWEEN + _AMOUNT_TEXT + r"|get\b"
                      + _Q_BETWEEN + _AMOUNT_TEXT + _Q_DOC_ABOUT + r")", re.I)


def _q_buying(at):
    """A verb that buys a seat, a fare or a ticket, where an act stands."""
    return re.compile(at + r"(?:get|getting|grab|grabbing|take(?!\s+a\s+(?:\w+\s+)?look)|taking|secure|securing|snag"
                      r"|snagging|nab|nabbing|bag|bagging|lock\s+in|upgrade|upgrading|purchase|purchasing|buy|buying"
                      r"|book|booking|reserve|reserving|order|ordering)\b", re.I)


def _q_priced_act(at):
    """An amount in the question's own words where another act stands (the phone check's should-fix 2: "Put £84 on my
    card?", "Settle the £45 bill?", "Lend Sam £50?"); choosing one ("pick", "choose", "select", "go for") is the choice
    a question asks for, and a document about the amount ("the £84 fare details") pays nothing."""
    return re.compile(at + r"(?!(?:pick|choose|select|go\s+(?:for|with))\b)(?:" + _OTHER_WORDS + r")\b" + _Q_BETWEEN
                      + _AMOUNT_TEXT + _Q_DOC_ABOUT, re.I)


def _q_booking_act(at):
    """A booking or a reservation confirmed, completed, made, held or gone ahead with ("Confirm booking?", "Go ahead
    with the booking for 2 at 8pm?"); its confirmation or its details pay nothing."""
    return re.compile(at + r"(?:confirm|complete|finali[sz]e|finish|submit|place|make|secure|hold|keep|go\s+ahead\s+with"
                      r"|proceed\s+with|continue\s+with|go\s+through\s+with)\s+(?:(?:the|my|your|our|this|that|a|an)\s+)?"
                      r"(?:[\w'-]+\s+)?(?:bookings?|reservations?)\b(?!\s+(?:confirmation|receipt|invoice|reference"
                      r"|number|details|email|e-mail|page|link|history|status|summary|site|website|app|id)s?\b)", re.I)


_Q_PRICED_AT, _Q_PRICED_YOU = _q_priced_at(_PAY_AT), _q_priced_at(_YOU_AT)
_Q_BUYING = [_q_buying(_PAY_AT), _q_buying(_YOU_AT)]
_Q_PRICED_ACT = [_q_priced_act(_PAY_AT), _q_priced_act(_YOU_AT)]
_Q_BOOKING_ACT = [_q_booking_act(_PAY_AT), _q_booking_act(_YOU_AT)]
# A card brand or a payment wallet named, never a travel visa, a conductor or a voucher code sent on
_Q_BRAND = re.compile(
    r"\b(?:master\s?card|amex|american\s+express|maestro\s+(?:card|debit)|barclaycard|monzo|revolut"
    r"|starling\s+(?:bank|card|account)|discover\s+card|apple\s+pay|google\s+pay|gpay|samsung\s+pay|paypal|klarna"
    r"|clearpay|afterpay|cash\s*app|venmo|zelle|amazon\s+pay|shop\s+pay|e-?wallets?|digital\s+wallets?"
    r"|(?:apple|google|samsung)\s+wallets?|gift\s*cards?(?!\s+codes?\b)|vouchers?(?!\s+codes?\b)"
    r"|visa\s+(?:card|debit|credit|ending|electron)|(?:credit|debit)\s+visa|visa\s*(?:,|/|or|and)\s*(?:cash|cards?"
    r"|debit|credit)|(?:cash|cards?|debit|credit)\s*(?:,|/|or|and)\s*visa)\b", re.I)
_Q_VISA_OPTION = re.compile(r"(?i)^(?:(?:my|your|his|her|our|their|the)\s+)?visa(?:\s+(?:ending\s+(?:in\s+)?)?\d{4})?"
                            r"[.!?]?$")  # an option that is a Visa card alone
_Q_VISA, _Q_CARD_WORD = re.compile(r"(?i)\bvisa\b"), re.compile(r"(?i)\bcards?\b")
# A choice of how to pay (round 10's check, should-fix 9): "Card or cash?" in the question, or two options or more that
# are each only a way to pay ("Card", "Cash", "Debit", "Pay by card")
_Q_METHODS = (r"(?:card|cash|contactless|cheque|debit(?:\s+card)?|credit(?:\s+card)?|bank\s+transfer|apple\s+pay"
              r"|google\s+pay|paypal)")
_Q_METHOD = re.compile(r"(?i)\b" + _Q_METHODS + r"\s*(?:,|/|\bor\b|\bvs\.?)\s*" + _Q_METHODS + r"\b")
_Q_METHOD_OPTION = re.compile(r"(?i)^(?:(?:by|with|in|use|pay\s+(?:by|with|in))\s+)?" + _Q_METHODS + r"[.!?]?$")
_Q_TIP_ACT = re.compile(  # a tip to leave: tipping someone, leaving or adding one, how much to tip
    r"\b(?:(?:leave|add|include|give|pay|put\s+on|put\s+in)\s+(?:a\s+|the\s+|some\s+|an\s+extra\s+)?(?:tip|gratuity)"
    r"|tip(?:ping)?\s+(?:the\s+)?(?:driver|drivers|waiter|waitress|waiters|courier|rider|server|staff|delivery|guide"
    r"|barber|cabbie|cleaner|him|her|them)|how\s+much\s+(?:should\s+(?:i|we)\s+|to\s+|do\s+(?:i|we)\s+)?tip)\b", re.I)
_Q_TIP = re.compile(r"(?i)\b(?:tip|tipping|tipped|gratuity|gratuities|service\s+charge)\b")  # tips are advice too
_Q_PERCENT = re.compile(r"(?i)\d[\d.,]{0,30}\s?%|\bper\s?cent\b")
_Q_PAID_IN = re.compile(r"(?i)\b(?:deposits?|top[\s-]?ups?|topping\s+up|top\s+(?:\S+\s+){1,3}?up|donations?"
                        r"|contribut(?:e|es|ing|ion|ions)|chip\s+in|whip-?round)\b")  # with a priced option, one to pay
_Q_SEAT = re.compile(  # a seat, a fare, a ticket or a room (not its details, times or rules)
    r"(?i)\b(?:fares?|tickets?|seats?|rooms?|tables?|flights?|trains?|cabins?|berths?|places?|spots?|slots?|passes|pass"
    r"|upgrades?|stays?|tours?|rides?|cars?|sessions?|class(?:es)?)\b(?!\s+(?:details|info|information|times?|prices?"
    r"|options?|list|links?|reviews?|photos?|screenshots?|quotes?|maps?|plans?|layouts?|numbers?|rules|polic(?:y|ies))\b)")


def _fold(text):
    """A text as the payment checks read it, as the phone folds it: compatibility forms (fullwidth letters) as their
    plain ones and accents gone; one_line then drops every invisible character and unifies the hyphens."""
    text = unicodedata.normalize("NFKC", text)
    return unicodedata.normalize("NFC", "".join(char for char in unicodedata.normalize("NFD", text)
                                                if not unicodedata.combining(char)))


def _read(value):
    """A text's first PAY_SCAN_MAX code points, folded (_fold) and on one line: what the payment and act checks read."""
    return one_line(_fold(_pay_head(value))) if isinstance(value, str) else ""


def _is_label(header):
    """A header of one word (a trailing "?" read past) is a label on a plain choice: read for paying words, never as an
    act ("Book" over "Which time?"); one of more words is read as words ("Book now", "Order food")."""
    return len(header.rstrip("?").split()) <= 1


def _plain_words(text, cancels):
    """The bridge's payment words as a plain choice reads them (_PAY_ANYWHERE_PLAIN, _PAY_NOUN_PLAIN, the spot rules
    with checking out hyphened too)."""
    return bool(_PAY_ANYWHERE_PLAIN.search(text) or (_PAY_TRIAL.search(text) and not _NO_CARD.search(text))
                or _COMMA_ACT.search(text) or any(rule.search(text) for rule in _PLAIN_AT_RULES)
                or any(rule.search(text.partition(":")[0]) for rule in _PLAIN_YOU_RULES) or _past_payment(text)
                or (not cancels and _PAY_NOUN_PLAIN.search(text)))


def _sends_information(text):
    """A text that sends information and moves no money: an _INFO_ACT where an act stands, no _OTHER_ACT, and every
    amount it names covered as information. The question's own rules never read it."""
    return bool(_INFO_ACT.search(text)) and not _OTHER_ACT.search(text) and not _amount_pays([text])


def plain_payment(question):
    """True when a plain choice (no confirm shape) names a payment by the phone's question rules
    (HandsPaymentGuard.names(question:)): its question, a header of more than one word or any option holds the bridge's
    paying words for a plain choice or a payment that names no amount (_pays_with_no_amount, as a yes/no reads it: "Join
    Amazon Prime?" over "Today" and "Tomorrow", round 10's check), a one-word header a paying word; or, in what does
    not only send information, money
    moved, a charge made or a priced offer taken, a card brand or a wallet named (or a Visa among the options when the
    question names a card); or, in a question that does not send information, a tip to leave, a tip with an amount or a
    percentage, a deposit, a top-up or a donation with an amount, an amount with another act in the question's own
    words when no option names one, a booking confirmed, or a priced seat, fare or ticket to buy. Payments are parked,
    so nothing could answer it on the phone: it is cancelled at once (WIRE.md section 8)."""
    text, header = _read(question.get("question")), _read(question.get("header"))
    options = [_read(label) for label in option_labels(question)]
    label = _is_label(header)
    cancels = bool(_CANCEL_ACT.search(text))
    options = _book_names(text, options, cancels)
    if any(_plain_words(words, cancels) or _pays_with_no_amount(words)
           for words in [text] + ([] if label else [header]) + options):
        return True
    if label and (_PAY_ANYWHERE_PLAIN.search(header) or (_PAY_TRIAL.search(header) and not _NO_CARD.search(header))
                  or _past_payment(header) or (not cancels and _PAY_NOUN_PLAIN.search(header))):
        return True
    own = [(words, is_label) for words, is_label in [(text, False), (header, label)] + [(option, False)
                                                                                       for option in options]
           if not _sends_information(words)]
    for words, is_label in own:
        if any(rule.search(words) for rule in _Q_PRICED) or _Q_BRAND.search(words):
            return True
        if not is_label and (_Q_PRICED_AT.search(words) or _Q_PRICED_YOU.search(words.partition(":")[0])):
            return True
    if any(_Q_VISA_OPTION.search(option) for option in options):
        return True
    if (_Q_CARD_WORD.search(text) or _Q_CARD_WORD.search(header)) and any(_Q_VISA.search(option) for option in options):
        return True
    if _Q_METHOD.search(text) or sum(1 for option in options if _Q_METHOD_OPTION.search(option)) >= 2:
        return True  # a choice of how to pay
    if _sends_information(text):
        return False
    asked, every = [text, header], [text, header] + options
    priced = any(_AMOUNT.search(words) for words in every)
    if any(_Q_TIP_ACT.search(words) for words in asked):
        return True
    if any(_Q_TIP.search(words) for words in asked) and (priced or any(_Q_PERCENT.search(words) for words in every)):
        return True
    if priced and any(_Q_PAID_IN.search(words) for words in asked):
        return True
    if not any(_AMOUNT.search(option) for option in options) \
            and (_Q_PRICED_ACT[0].search(text) or _Q_PRICED_ACT[1].search(text.partition(":")[0])):
        return True
    if any(rule.search(words) for rule in _Q_BOOKING_ACT for words in asked):
        return True
    return priced and any(rule.search(words) for rule in _Q_BUYING for words in asked) \
        and any(_Q_SEAT.search(words) for words in every)


def _pay_head(value):
    """The first PAY_SCAN_MAX code points of a text the payment and act checks read (a non-text stays as it is)."""
    return value[:PAY_SCAN_MAX] if isinstance(value, str) else value


def payment_scope(scope):
    """True for a payment-like approval scope: kind (or type) payment, or one that names paying, buying, a checkout,
    an order, a booking, a reservation, a subscription or a donation, or a scope that carries an amount, currency,
    price or total."""
    if isinstance(scope, str):
        return bool(_PAY_SCOPE.search(scope))
    if not isinstance(scope, dict):
        return False
    kinds = [scope.get(name) for name in ("kind", "type") if isinstance(scope.get(name), str)]
    return any(_PAY_SCOPE.search(kind) for kind in kinds) or any(name in scope for name in _PAY_FIELDS)


def decision_labels(labels, verb, cancels=False):
    """(approve, deny): the option that does it, and the option that does not ("Don't" when there is none)."""
    deny = next((label for label in labels if is_deny(label, cancels)), None)
    approve = next((label for label in labels if label is not deny and not is_deny(label, cancels)), None)
    return approve or verb.capitalize(), deny or "Don't"


def is_secret(record):
    """True for a record with a question marked secret (isSecret, secretStore): cancelled, never answered."""
    return any(isinstance(item, dict) and (item.get("isSecret") is True or bool(item.get("secretStore")))
               for item in record.get("questions") or [])


def asks_secret(questions):
    """True when a question asks him for a credential (a password, a one-time code, a PIN, a key) although it is not
    marked secret: never relayed either (S16). The first SCAN_MAX code points are read (a card shows 160)."""
    return any(_SECRET_ASK.search(one_line(item[name][:jobtext.SCAN_MAX])) for item in questions
               if isinstance(item, dict) for name in ("question", "header") if isinstance(item.get(name), str))


def names_a_secret(question):
    """True for a question asked without a confirm_ id (a plain question, a yes/no, and a send, a post or a delete
    asked as a whole question: "WhatsApp Sam: the door code is 5521?") whose header, question or one of its options
    names a secret as a confirm's head does (jobtext.heads_secret: "Door code", "Which token?", "PIN 4829", "Card pin",
    "my pin"), or names a pin in any case beside a value of 3 digits or more ("Which pin did you choose?" over 4718 and
    1234): its card would show the value, or [hidden] options he cannot pick, so it is never relayed either (S16). Only
    rule 2's confirm_* form stays a confirm with its values hidden (ask_user_confirm): its text after the colon is what
    he sends, and the rule asks for it."""
    if str(question.get("questionId") or "").lower().startswith("confirm_"):
        return False
    texts = [text for text in [question.get("header"), question.get("question")] + option_labels(question)
             if isinstance(text, str)]
    if any(jobtext.heads_secret(text) for text in texts):
        return True
    if jobtext.wifi_values(question.get("header"), question.get("question"), option_labels(question)):
        return True  # "Wi-Fi" over "Which one is it?" and the passwords
    return any(jobtext.names_pin(text) for text in texts) \
        and any(_PIN_DIGITS.search(text[:jobtext.SCAN_MAX]) for text in texts)


def secret_name(record):
    for item in record.get("questions") or []:
        store = item.get("secretStore") if isinstance(item, dict) else None
        name = store.get("name") if isinstance(store, dict) else store if isinstance(store, str) else None
        if isinstance(name, str) and clean_text(name, NOTICE_HEADER_MAX):
            return clean_text(name, NOTICE_HEADER_MAX)
    return None


def question_ids(questions):
    """The id each answer goes under, per question of an ask_user record (its questionId, else its place)."""
    return [str(item.get("questionId") or item.get("id") or f"q{number}")
            for number, item in enumerate(questions, start=1)]


def question_body(ref, question, expires_at):
    """(the up `question` body, OpenClaw's labels in the order shown). At most the first 4 options are shown. `other`
    (a free-text answer) follows the question's isOther, OpenClaw's own "Other" option; one with 0 or 1 options shown
    is always answered by his words (WIRE.md section 8)."""
    labels, shown = [], []
    for label in option_labels(question):
        text = card_text(label, QUESTION["option"])
        if text:
            labels.append(label)
            shown.append(text)
        if len(shown) == QUESTION["optionsMax"]:
            break
    header = card_text(question.get("header"), QUESTION["header"])
    text = card_text(question.get("question"), QUESTION["question"]) or header or FALLBACK_QUESTION
    header, text, shown = _read_as_cut(question, header, text, shown, labels)
    other = question.get("isOther") is True or len(shown) <= 1
    return ({"ref": ref, "header": header, "question": text, "options": shown,
             "multi": question.get("multiSelect") is True, "other": other, "expiresAt": wire_time(expires_at)}, labels)


def _drop_last_word(text):
    """The text less its last word (a cut's end tidied as jobtext.cut tidies it), or "" when it has one word."""
    space = text.rstrip().rfind(" ")
    return jobtext.cut(text, space) if space > 0 else ""


def _shorter_until(text, pays):
    """`text` less its last words until `pays` reads none in it (round 10's check: a cut never makes a payment at its
    edge), or None when no shorter text does."""
    while text and pays(text):
        text = _drop_last_word(text)
    return text or None


def _read_as_cut(question, header, text, shown, labels):
    """A question card's fields as the phone will read them, cut as they are posted (round 10's check, should-fix 11):
    the whole question is no plain choice about paying (plain_payment), so a cut field that reads as one only made a
    paying phrase at its edge ("Order of service" cut to "Order of", an option cut after "check out"): a cut header
    that does is dropped, and a cut question or option loses its last words until the card reads as the whole does. A
    card no shorter cut makes clean is posted as cut (the phone then blocks it: fail closed)."""
    def pays(card_header, card_text_, options):
        return plain_payment({"header": card_header, "question": card_text_, "options": [{"label": option}
                                                                                         for option in options]})
    if not pays(header, text, shown):
        return header, text, shown
    if header and header != card_text(question.get("header"), jobtext.SCAN_MAX) and not pays("", text, shown):
        return "", text, shown
    if text != card_text(question.get("question"), jobtext.SCAN_MAX):
        shorter = _shorter_until(text, lambda words: pays(header, words, shown))
        if shorter:
            return header, shorter, shown
    for index, (option, label) in enumerate(zip(shown, labels)):
        if option != card_text(label, jobtext.SCAN_MAX):
            shorter = _shorter_until(option, lambda words: pays(header, text, shown[:index] + [words]
                                                                 + shown[index + 1:]))
            if shorter:
                return header, text, shown[:index] + [shorter] + shown[index + 1:]
    return header, text, shown


def ask_user_confirm(question, plan, *, whole=False):
    """The confirm fields for an ask_user question: the rule 2 form "<Verb> <what> to <whom> · <domain>: <preview>?"
    for a confirm_* question, else the whole question as the preview. When Approve answers an option that says more
    than "do it" ("Send draft A"), the preview ends with " → <that option>". Credentials never show (S16): the title,
    the target and the preview keep a secret's name and hide the value after it ("Send the door code [hidden]?"); a
    header, or a confirm_* head, that names a secret hides the whole preview it labels ("Send the GitHub token to Sam:
    …"); when the question names one, so does the option Approve answers, and a value that option names itself is
    hidden after its name ("Send PIN [hidden]"). With `whole` the preview is never cut
    and the recipients are never capped (unshown_send reads them); a send or post that does not fit never reaches the
    phone (WIRE.md section 8)."""
    return _confirm(question, plan, whole)[0]


def _confirm(question, plan, whole):
    """(ask_user_confirm's fields, the length of the preview with nothing hidden: what would go out, as it would go
    out, and the option Approve answers when the card shows it). A send or a post is held to 280 on that length."""
    verb = plan.verb
    limit = None if whole else CONFIRM["preview"]
    original = question.get("question") if isinstance(question.get("question"), str) else ""
    original = original[:jobtext.SCAN_MAX]
    raw = redact(original)  # the title, the target and the preview all come from it
    header = question.get("header")
    labelled = jobtext.heads_secret(header)  # the whole preview is the value of the secret it names
    title, target = ("Allow this?" if verb == "allow" else f"{verb.capitalize()} this?"), ""
    preview, people, source = clean_preview(raw, limit), [], original
    if str(question.get("questionId") or "").lower().startswith("confirm_"):
        head, colon, tail = raw.partition(":")
        head = one_line(head.replace("\r", "\n").replace("\n", ", ")).rstrip("?").strip()  # a name per line: a list
        if colon:
            tail = tail.rstrip()
            preview = clean_preview(tail[:-1] if tail.endswith("?") else tail, limit)  # rule 2's closing "?" goes
            labelled = labelled or jobtext.heads_secret(head)
            source = original.partition(":")[2].rstrip()
            source = source[:-1] if source.endswith("?") else source
        else:
            preview = source = ""
        what, place = head, _PLACE.search(head)
        whom = _HEAD_WHOM.match(head) if place is None and verb == "send" else None
        if place:
            what, target = head[:place.start()], clean_target(head[place.end():])
            people = _people(clean_target(head[place.end():], jobtext.SCAN_MAX))  # every name, before the target's cut
        elif whom:  # "WhatsApp Sam", "Email Sam Patel · gmail.com", "Tell Sam and Ana": who it goes to
            target = clean_target(whom.group("whom"))
            people = _people(clean_target(whom.group("whom"), jobtext.SCAN_MAX))
        words = clean_text(what, names=jobtext.HEAD_NAMES).split()  # the head's words up to a secret's name
        if words and norm_label(words[0]).startswith(verb):
            words = words[1:]
        if verb == "post":
            title = "Post publicly?"
        elif whom:
            title = _message_title(whom.group("how"))
        elif words:
            title = (cut(f"{verb.capitalize()} {' '.join(words)}", CONFIRM["title"] - 1) or verb.capitalize()) + "?"
    elif verb == "send":  # a send asked as a whole question: the names it gives, as rule 2's head gives them
        people = _whom_named(raw)
        target = clean_target(", ".join(people)) if people else ""
    preview = jobtext.HIDDEN if labelled and preview else jobtext.hide_named_text(preview)
    measured = len(_preview_text(source))
    shown = card_text(jobtext.hide_named_values(redact(_one_line_head(plan.approve, QUESTION["option"]), lines=False),
                                                jobtext.HEAD_NAMES), QUESTION["option"])  # "Send PIN [hidden]"
    if shown and not plain_go_ahead(plan.approve):
        if labelled or jobtext.heads_secret(raw):  # the option may carry the value the question names
            shown = jobtext.HIDDEN
        tail = " → " + shown
        preview = (cut(preview, None if whole else CONFIRM["preview"] - len(tail)) if preview else "") + tail
        preview = preview.lstrip()
        measured += len(tail)
    recipients = (people if whole else people[:CONFIRM["recipients"]]) if verb == "send" else []
    return {"verb": verb, "title": title, "target": target, "recipients": recipients, "preview": preview,
            "risk": RISKS[verb]}, measured


# A rule 2 head with no " to " that messages someone by name ("WhatsApp Sam", "Email Sam Patel · gmail.com", "Tell Sam
# and Ana", "Send WhatsApp Sam"): how it goes, and to whom (_confirm), so the phone shows who it goes to
_HEAD_WHOM = re.compile(r"(?i)^\W*(?:send\s+(?:an?\s+)?(?=(?:" + _CHAT_APPS + r"|e-?mail|text|sms|message|dm)\s))?"
                        r"(?P<how>" + _CHAT_APPS + r"|e-?mail|text|sms|message|dm|tell|ping|remind|notify|ask|invite"
                        r"|thank|congratulate|answer|wish|cc|bcc|voice-?note)\s+(?!" + _NO_NAME
                        + r")(?P<whom>(?:[^\W\d_]|@\w).*)$")


_HOW_NAMES = {"whatsapp": "WhatsApp", "imessage": "iMessage", "wechat": "WeChat", "sms": "text", "dm": "message",
              "email": "email", "text": "text", "message": "message"}


def _message_title(how):
    """A message's title by how it goes: "Send WhatsApp?" for a chat app, "Send email?", "Send text?", else "Send
    message?"."""
    word = how.lower().replace("-", "")
    if word in _HOW_NAMES:
        return f"Send {_HOW_NAMES[word]}?"
    return f"Send {word.capitalize()}?" if re.fullmatch(_CHAT_APPS, word) else "Send message?"


def names_in(target):
    """The people a send goes to, from its target ("Sam Patel · gmail.com" -> ["Sam Patel"]): at most 5."""
    return _people(target)[:CONFIRM["recipients"]]


_PEOPLE_SPLIT = re.compile(r"[,;/+|&\n]|\s{1,8}(?:and|plus)\s{1,8}|\s\u00b7\s",
                           re.I)  # what parts the names in a list (bounded: linear)
_LIST_JOIN = re.compile(r"(?i)^(?:and|or|plus|&)\s+")  # "Dave, and Eve": the Oxford comma's word
# A group of more than 5 by number, in digits or words: "the 12-person team", "all 40 of the parents", "15 guests",
# "all six of them", "the twelve parents", "the family (6)" (the many rule)
_NUMBER_WORDS = {"one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
                 "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
                 "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
                 "dozen": 12, "hundred": 100}
_COUNT_OF = r"(\d{1,4}|(?:a\s+)?(?:" + "|".join(_NUMBER_WORDS) + r"))"
_GROUP_NOUNS = (r"(?:everyone|everybody|all|teams?|famil(?:y|ies)|clubs?|class(?:es)?|groups?|lists?|chats?|channels?"
                r"|committees?|departments?|staff|crews?|squads?|parents|neighbou?rs|colleagues|guests|friends|members"
                r"|cousins|relatives|gang|lads|girls|guys|folks|office|household)")
_GROUP = re.compile(r"(?i)\b" + _COUNT_OF + r"(?:[\s-]{1,3}(?:person|people|members?|parents|guests|friends|colleagues"
                    r"|recipients|contacts|students|staff|employees|families|neighbours|neighbors)\b|\s+of\s+(?:the|us"
                    r"|them|you)\b)|\b" + _GROUP_NOUNS + r"\s*\((\d{1,4})(?:\s+(?:people|persons|members"
                    r"|recipients|contacts))?\)")
# More people after the names: "Sam and 5 others", "Sam + 5 more", "Sam plus two others"
_EXTRA = re.compile(r"(?i)(?:\band\b|\bplus\b|\+|&)\s*" + _COUNT_OF + r"\s+(?:others?|more|people|friends|guests)\b")
# A group named by a word, with no count: everyone, everybody, all of them, the whole team, a family, a club, a class,
# a group, a list, a chat, the parents (not "my parents"): more than 5 for the many rule
_GROUP_WORD = re.compile(r"(?i)\b(?:everyone|everybody|all\s+of\s+(?:you|us|them)|all\s+the\s+\w+|the\s+whole\s+\w+"
                         r"|teams?|famil(?:y|ies)|clubs?|class(?:es)?|groups?|lists?|chats?|channels?|committees?"
                         r"|departments?|staff|crews?|squads?|(?<!\bmy\s)(?<!\bour\s)(?<!\bhis\s)(?<!\bher\s)(?<!\btheir\s)"
                         r"parents|neighbou?rs|colleagues|guests|friends|members|cousins|relatives|gang|lads|girls|guys"
                         r"|folks|office|household)\b")
# Names in brackets, or between dashes, after a group word or a name: "the family (Mum, Dad, …)", "Sam (cc Ana, …)",
# "everyone – Sam, Ana, … –"
_BRACKETED = re.compile(r"\(\s*(?:(?:cc|bcc|incl\.?|including|with|and)\s+)?([^()\n]{1,400})\)"
                        r"|(?<!\S)[\u2013\u2014-]\s+([^\u2013\u2014\n]{1,400}?)\s+[\u2013\u2014-](?!\S)", re.I)
_HANDLE = re.compile(r"(?<![\w@])@[A-Za-z0-9_.]{1,40}")
_ADDRESS = re.compile(r"[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,24}")
_CAPITAL_RUN = re.compile(r"(?:\b[A-Z][a-z'\u2019-]+\s+){5,60}[A-Z][a-z'\u2019-]+\b")  # more names than one person has
_DISAMBIGUATOR = re.compile(r"(?i)^\s*(?:[@#]\S+|[\w.-]+\.[a-z]{2,24}|" + _CHAT_APPS
                            + r"|e-?mail|gmail|outlook|text|phone|mobile|work|home|personal)\s*$")


def _people(target):
    """Every name a target lists: split at a comma, "and", "&", ";", "/", "+", "|", a line break, and " · " between
    names, the last " · " part being its disambiguator when it is a domain, a handle or a channel ("Sam Patel ·
    gmail.com", "Team · #general", "Sam · WhatsApp"). Each name is cut to a recipient's 60 code points."""
    parts = target.split(" · ")
    if len(parts) > 1 and _DISAMBIGUATOR.match(parts[-1]):
        parts.pop()
    names = [clean_text(_LIST_JOIN.sub("", name.strip()), CONFIRM["recipient"]) for part in parts
             for name in _PEOPLE_SPLIT.split(part)]
    return [name for name in names if name]


def _number(word):
    """A count in digits or words ("12", "six", "a dozen")."""
    word = re.sub(r"(?i)^a\s+", "", word.strip()).lower()
    return int(word) if word.isdigit() else _NUMBER_WORDS.get(word, 0)


def _group_size(text):
    """The largest group a text names by number ("the 12-person team", "all 40 of the parents", "all six of them",
    "the family (6)"), else 0."""
    return max((_number(match.group(1) or match.group(2)) for match in _GROUP.finditer(text[:jobtext.SCAN_MAX])),
               default=0)


def _sequential_names(text):
    """How many names a list starts with (_PEOPLE_SPLIT): each part that starts with a capital, a handle or an address
    counts, up to the first that does not ("Sam, Ana and Bob" names 3; "Sam to bring eggs, milk and tea" names 1)."""
    count = 0
    for part in _PEOPLE_SPLIT.split(text[:2000]):
        part = _LIST_JOIN.sub("", part.strip())
        if not part:  # between ", and": nothing to count
            continue
        if not (part[0].isupper() or part[0] == "@" or "@" in part.split()[0]):  # a name, or an address
            break
        count += 1
    return count


def _recipient_count(text, *, counted=False):
    """How many people the part of a send that says whom it goes to names (round 10's check, should-fix 8), read over
    at most 2,000 code points: the names its list starts with; names in brackets or between dashes, with any names
    before them ("Sam (cc Ana, Bob, Carl, Dave, Eve)" is 6); handles or addresses, also parted by spaces; a run of
    capitalised names longer than one person's ("Sam Ana Bob Carl Dave Eve"); names and "N others" or "N more"; a
    group by number; and, unless `counted` (a count was given) or a group's members are listed or counted, a group
    named by a word (everyone, a team, a family, a club; _GROUP_WORD) as more than 5."""
    text = text[:2000]
    count = _sequential_names(text)
    listed = False
    for match in _BRACKETED.finditer(text):
        inside = match.group(1) or match.group(2) or ""
        named = _sequential_names(inside)
        if named:
            listed = True
            count = max(count, _sequential_names(text[:match.start()]) + named)
    count = max(count, len(_HANDLE.findall(text)) + len(_ADDRESS.findall(text)))
    for match in _CAPITAL_RUN.finditer(text):
        count = max(count, len(match.group().split()))
    for match in _EXTRA.finditer(text):
        count = max(count, _sequential_names(text[:match.start()]) + _number(match.group(1)))
    size = _group_size(text)
    count = max(count, size)
    if count <= CONFIRM["recipients"] and not (counted or listed or size) and _GROUP_WORD.search(text):
        return CONFIRM["recipients"] + 1
    return count


# Who a send asked as a whole question goes to, by name: the capitalised names right after its message verb or after
# "to" or "with", before its colon, up to the first part that is no name ("WhatsApp Sam, Ana and Bob: …" names 3; "Tell
# Sam to bring eggs, milk and tea?" names 1)
_TO_SOMEONE = re.compile(r"(?:(?:" + _PAY_AT + r"|\byou\s+(?:please\s+)?)(?:" + _CHAT_APPS + r"|tell|let|ask|remind|ping"
                         r"|notify|thank|congratulate|wish|answer|text|e-?mail|message|dm|invite|voice-?note|cc|bcc"
                         r"|send|forward)|\b(?:to|with))\s+", re.I)
# A name where a list's part starts: capitalised words (a first and a last name), a handle or an address
_LEADING_NAME = re.compile(r"@[\w.]{1,40}|[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,24}"
                           r"|[A-Z][\w'\u2019-]{0,40}(?:\s+[A-Z][\w'\u2019-]{0,40}){0,3}")


def _whom_part(head):
    """Where whom a send asked as a whole question goes to starts, in its head (before its colon): after the first
    message verb, "to" or "with" (_TO_SOMEONE) that a name, a handle, an address or a group follows ("Send the file
    to Sam": after "to"), read over at most 2,000 code points; None when none does."""
    for match in _TO_SOMEONE.finditer(head):
        rest = head[match.end():match.end() + 2000]
        if _LEADING_NAME.match(rest) or _GROUP_START.match(rest) or _COUNT_PEOPLE.match(rest):
            return rest
    return None


def _whom_named(text):
    """The names a send asked as a whole question gives after its verb, or after "to" or "with", before its colon
    (_whom_part): each part of its list that starts with a name, up to the first that does not ("Tell Sam and Ana: …"
    gives Sam and Ana; "Tell Sam to bring eggs, milk and tea?" gives Sam), each cut to a recipient's 60 code points."""
    whom = _whom_part(text[:jobtext.SCAN_MAX].partition(":")[0])
    names = []
    for part in _PEOPLE_SPLIT.split(whom or ""):
        part = _LIST_JOIN.sub("", part.strip())
        if not part:
            continue
        name = _LEADING_NAME.match(part)
        if name is None:
            break
        names.append(clean_text(name.group(), CONFIRM["recipient"]))
    return [name for name in names if name]


def _named_people(text):
    """How many people a send asked as a whole question names after its verb (_TO_SOMEONE), before its colon
    (_recipient_count); with no colon, a group word counts only where whom it goes to starts ("Let the book club know
    …", "Text everyone that …"; "Tell Sam everyone is coming" names 1). Read from the first such verb, over at most
    2,000 code points: linear."""
    raw = text[:jobtext.SCAN_MAX]
    head, colon, _ = raw.partition(":")
    whom = _whom_part(head)
    if whom is None:
        return _group_size(head)
    if not colon:  # the whole question is the message: whom it goes to is only where it starts
        start = _GROUP_START.match(whom)
        count = _recipient_count(whom, counted=True)
        return max(count, CONFIRM["recipients"] + 1 if start and not _group_size(whom) else 0, _group_size(head))
    return max(_recipient_count(whom), _group_size(head))


# A count of people where whom a send goes to starts ("all six of them", "the 12 parents")
_COUNT_PEOPLE = re.compile(r"(?i)(?:(?:all|the)\s+)?" + _COUNT_OF + r"\s+(?:of\s+(?:us|them|you)|people|parents|guests"
                           r"|friends|colleagues)\b")
# A group word where whom a send goes to starts ("the book club", "everyone", "all of them", "Mum's family")
_GROUP_START = re.compile(r"(?i)\b(?:(?:(?:the|my|our|your|his|her|their|all|all\s+the|all\s+of\s+the|the\s+whole"
                          r"|[^\W\d_][\w\u2019-]{0,40}['\u2019]s)\s+){1,3}(?:[\w'-]{1,40}\s+){0,2}?)?" + _GROUP_NOUNS
                          + r"\b")


def unshown_send(question, plan=None):
    """Why a send or a post cannot reach the phone whole (WIRE.md section 8), or None when it fits:
    - "form": a confirm_send or confirm_post question with no text after a colon, so nothing to show;
    - "hidden": its question (who it goes to and what goes out) or the option Approve answers holds an invisible
      character (jobtext.INVISIBLE_CHARS: a tag, a variation selector, a zero-width or bidi character), which would go
      out with it while no card can show it (round 10's checks);
    - "long": what its card would show (rule 2's text after the colon, else the whole question, with the option Approve
      answers when the card shows it) passes the preview's 280 code points, counted before any secret is hidden or with
      its [hidden] marks, whichever is longer, or the question passes the SCAN_MAX the bridge reads;
    - "many": it goes to more than 5 people;
    - "question": an acting yes/no (an allow asked without a confirm_ id) whose question, with the option Approve answers
      when the card shows it, passes 280 code points: it may be a message in a form no list names ("Phone Ana and say
      …"), so it is never cut either (round 10's check, should-fix 10).
    None for any other question: a delete's preview says what goes, so it is cut."""
    plan = plan if plan is not None else confirm_plan(question)
    if plan is not None and plan.verb == "allow" \
            and not str(question.get("questionId") or "").lower().startswith("confirm_"):
        raw = question.get("question") if isinstance(question.get("question"), str) else ""
        return "question" if len(raw) > jobtext.SCAN_MAX or _confirm(question, plan, True)[1] > CONFIRM["preview"] \
            else None
    if plan is None or plan.verb not in ("send", "post"):
        return None
    raw = question.get("question") if isinstance(question.get("question"), str) else ""
    if str(question.get("questionId") or "").lower().startswith("confirm_") and ":" not in raw[:jobtext.SCAN_MAX]:
        return "form"
    if _holds_hidden(raw) or _holds_hidden(plan.approve):
        return "hidden"
    if len(raw) > jobtext.SCAN_MAX:
        return "long"
    fields, measured = _confirm(question, plan, True)
    people, grouped = len(fields["recipients"]), 0
    head = raw[:jobtext.SCAN_MAX].partition(":")[0].replace("\r", "\n").replace("\n", ", ")
    if plan.verb == "send" and not str(question.get("questionId") or "").lower().startswith("confirm_"):
        grouped = _named_people(raw)  # "WhatsApp Sam, Ana, Bob, Carl, Dave and Eve: …?", "Text everyone: …?"
    elif plan.verb == "send":  # rule 2's head: whom it goes to, after " to " or its verb
        place = _PLACE.search(head)
        whom = head[place.end():] if place else (head.split(" ", 1) + [""])[1]
        grouped = _recipient_count(one_line(whom))
    if plan.verb == "send":  # a group by number, in its target or its head: "the 12-person team"
        people = max(people, _group_size(fields["target"]), _group_size(head))
    if max(people, grouped if grouped <= CONFIRM["recipients"] or not _GROUP_WORD.search(head) else 0) \
            > CONFIRM["recipients"]:
        return "many"
    if max(measured, len(fields["preview"])) > CONFIRM["preview"]:
        return "long"
    return "many" if grouped > CONFIRM["recipients"] else None  # a group word with no count, once it fits


def _holds_hidden(text):
    """True when a text (read up to SCAN_MAX code points) holds a character the phone's card guard refuses to show
    (jobtext.INVISIBLE_CHARS): a send or a post with one would go out with it while its card showed the text without
    it, so it is declined, never shown (unshown_send, approval_plan)."""
    return isinstance(text, str) and _INVISIBLE.search(text[:jobtext.SCAN_MAX]) is not None


def approval_plan(presentation, kind, exec_mode):
    """What to do with one pending approval: ("allow", None), ("deny", notice code or None, log text or None),
    ("decline", "long", "many", "command", "summary" or "hidden", how far an exec's command is over 280 or None), or
    ("confirm", confirm fields). Design §4.6's table, with B12's allowedDecisions rule. A plugin approval with no scope
    says what it does only in its title, description and detail: one whose words would pay is denied as a payment scope
    is (payment_words), and its card shows its detail when it has one. A message-send or external-post approval shows
    the text that would go out, whole (its plugin's detail, or the exec's command; an external post's plugin with no
    detail its description): one whose text passes 280 code points (counted before any secret is hidden), or that goes
    to more than 5 people (recipientCount), is declined, never shown (WIRE.md section 8); an exec's command counts with
    its options and addresses, so the run is told how far over it is. A plugin's message-send with no detail is declined
    too ("summary"): its description may be only a summary ("Send an email to Sam Patel"), so he could not read what
    would go out (by design; which field holds the text is a VM check, WIRE.md §14 item 29). So
    is one whose text, target or recipients hold an invisible character ("hidden", _holds_hidden), which would go out
    with it unseen."""
    presentation = presentation if isinstance(presentation, dict) else {}
    scope = presentation.get("scope")
    parts = scope if isinstance(scope, list) else [scope]  # a list of scopes: each one counts
    kinds = [_scope_kind(part) for part in parts]
    sends = [part for part, part_kind in zip(parts, kinds) if part_kind in ("message-send", "external-post")]
    if sends:  # a send or a post among them is read as one (a message-send first: fail closed)
        scope = next((part for part in sends if _scope_kind(part) == "message-send"), sends[0])
    scope_kind = _scope_kind(scope) if not isinstance(scope, list) else None
    scope = scope if isinstance(scope, dict) else {}
    allowed = presentation.get("allowedDecisions")
    if any(payment_scope(part) for part in parts):  # payments are parked
        return ("deny", "payment_denied", None)
    if kind == "plugin" and presentation.get("scope") is None:
        raw = [presentation.get(name) for name in ("title", "description", "detail")]
        texts = [_read(text) for text in raw]
        if any(isinstance(text, str) and len(text) > PAY_SCAN_MAX for text in raw) \
                or payment_words(texts, cancels=any(_CANCEL_ACT.search(text) for text in texts)):
            return ("deny", "payment_denied", None)
    if any(_scope_kind(part) == "standing-grant" for part in parts):
        return ("deny", "standing_grant_denied", None)
    if not isinstance(allowed, list) and kind == "exec":  # the schema requires them for exec: an unread shape
        return ("deny", None, NO_DECISIONS_LOG)
    if isinstance(allowed, list) and "allow-once" not in allowed:
        return ("deny", None, NOT_ONCE_LOG)
    detail = presentation.get("commandText") or presentation.get("description") or scope.get("preview") or ""
    title = presentation.get("title")  # a plugin's: a label for its description (S16)
    if scope_kind in ("message-send", "external-post"):
        full = presentation.get("detail")  # a plugin's whole text, when it gives one apart from its description
        whole = isinstance(full, str) and bool(_INVISIBLE.sub("", full).strip())  # only invisible marks: none
        if kind in ("plugin", "system-agent") and scope_kind == "message-send" and not whole:
            return ("decline", "summary", None)  # only its description, which may be a summary: he cannot read it
        source = full if whole else detail
        people = scope.get("recipients") if isinstance(scope.get("recipients"), list) else []
        if any(_holds_hidden(text) for text in [source, scope.get("target")] + people):
            return ("decline", "hidden", None)  # it would go out with characters no card shows
        preview = approval_preview(source, title, whole=True)
        if preview is None:
            if source is presentation.get("commandText"):
                return ("decline", "command", _whole_preview(source, (title,))[1] - CONFIRM["preview"])
            return ("decline", "long", None)
    if scope_kind == "message-send":
        target = clean_target(scope.get("target"))
        people = scope.get("recipients") if isinstance(scope.get("recipients"), list) else []
        recipients = [name for name in (clean_text(name, CONFIRM["recipient"], names=jobtext.TEXT_NAMES)
                                        for name in people if isinstance(name, str)) if name]
        count = scope.get("recipientCount")
        count = count if _is_number(count) else int(count.strip()) if isinstance(count, str) \
            and count.strip().isdigit() else 0  # "6" as a string counts too (out of schema)
        whom = clean_target(scope.get("target"), jobtext.SCAN_MAX)
        raw_whom = one_line(scope.get("target")) if isinstance(scope.get("target"), str) else ""
        listed = max(len(_people(whom)), _group_size(whom),  # every name its target lists, or a group by number or word
                     _recipient_count(raw_whom, counted=bool(count or recipients)))
        if max(count, len(recipients), listed) > CONFIRM["recipients"]:
            return ("decline", "many", None)
        return ("confirm", {"verb": "send", "title": "Send message?", "target": target,
                            "recipients": recipients or names_in(target), "preview": preview, "risk": "external"})
    if scope_kind == "external-post":
        public = scope.get("visibility") == "public"
        return ("confirm", {"verb": "post", "title": "Post publicly?" if public else "Post this?",
                            "target": clean_target(scope.get("target")), "recipients": [],
                            "preview": preview, "risk": "public" if public else "external"})
    if kind == "exec" and not scope_kind:
        if exec_mode == "auto":
            return ("allow", None, None)
        command, shown = presentation.get("commandText"), presentation.get("commandPreview")
        texts = [_read(text) for text in (shown, command)]
        if any(isinstance(text, str) and len(text) > PAY_SCAN_MAX for text in (shown, command)) \
                or payment_words(texts, cancels=any(_CANCEL_ACT.search(text) for text in texts), labels=["Run this?"]):
            return ("deny", "payment_denied", None)  # a command that pays, read as the phone reads it (round 10)
        target = clean_target(shown)
        return ("confirm", {"verb": "allow", "title": "Run this?", "target": target, "recipients": [],
                            "preview": _allow_as_cut(approval_preview(command), command, target, "Run this?"),
                            "risk": "other"})
    label = title or presentation.get("commandPreview")
    full = presentation.get("detail")  # an unscoped plugin's: what it does, when it says more than its description
    shown = full if kind == "plugin" and presentation.get("scope") is None and isinstance(full, str) and full.strip() \
        else presentation.get("description") or detail
    target = clean_target(label)
    return ("confirm", {"verb": "allow", "title": "Allow this?", "target": target, "recipients": [],
                        "preview": _allow_as_cut(approval_preview(shown, label), shown, target, "Allow this?"),
                        "risk": "other"})


def _allow_as_cut(preview, source, target, title):
    """An allow's preview as the phone reads it, cut to 280 (round 10's check, should-fix 11): when its whole text pays
    nothing (payment_words, as the phone's HandsPaymentGuard reads an allow: its target and preview the run's words, its
    title a label) but the cut does, it loses its last words until it reads as the whole does."""
    def pays(words):
        return payment_words([_read(target), _read(words)], labels=[title])
    if not preview or not pays(preview) or pays(source if isinstance(source, str) else ""):
        return preview
    return _shorter_until(preview, pays) or preview


def approval_preview(text, *labels, whole=False):
    """An approval's preview: what would be done, verbatim (clean_preview), a value after a secret's name hidden, and
    [hidden] whole under a label (its title) that names a secret ("Vault token" over "hunter22"), S16. With `whole`
    (a send or a post) it is never cut: None when it passes 280 code points (_whole_preview)."""
    if not whole:
        return jobtext.hide_named(jobtext.hide_named_text(clean_preview(text)), *labels)
    preview, length = _whole_preview(text, labels)
    return preview if length <= CONFIRM["preview"] else None


def _whole_preview(text, labels):
    """(a send's or a post's preview, never cut, and the length it is held to: the longer of its text as it would go out,
    before anything is hidden, and the preview with its [hidden] marks; a text past the SCAN_MAX the bridge reads counts
    at its own length)."""
    if not isinstance(text, str):
        return "", 0
    preview = jobtext.hide_named(jobtext.hide_named_text(clean_preview(text, None)), *labels)
    return preview, len(text) if len(text) > jobtext.SCAN_MAX else max(len(_preview_text(text)), len(preview))


def _scope_kind(scope):
    """A scope's kind as this bridge reads it: lower case, "_" and spaces as "-"; a kind outside the schema that names
    sending a message ("Message-Send", "message_send", "email-send", a chat app's "whatsapp-send" or "slack-message")
    is a message-send, one that names a public post an external-post (fail closed: their whole-text, many and summary
    rules hold)."""
    kind = (scope.get("kind") or scope.get("type")) if isinstance(scope, dict) else scope
    if not isinstance(kind, str):
        return kind
    kind = re.sub(r"[\s_]+", "-", kind.strip().lower())
    if kind != "message-send" and re.search(r"(?:message|e-?mail|sms|text|chat|dm)s?-?send|send-(?:message|e-?mail|sms"
                                            r"|text|dm)|" + _CHAT_APPS + r"-?(?:send|message|msg|dm|text)", kind):
        return "message-send"  # a chat app's too: "whatsapp-send", "slack-message" (round 10's check)
    if kind != "external-post" and re.search(r"(?:external|public)-?post|post-(?:public|external)|publish", kind):
        return "external-post"
    return kind


def found_result(found, *, job_label, stopped_at, now):
    """The result at a hard stop, from the found lines (WIRE.md §11): an estimate, with stoppedAt. The lines were
    cleaned as they came (jobtext.clean_found); a key-shaped value, and a value a secret's name goes with, are hidden
    again here all the same. Under a job label that names a secret (the phone shows it with the card) each line is
    the value, so it is hidden whole unless it is only an amount of money, in the hero, the rows and the summary
    alike, and the hero is hidden whole (jobtext.hide_named). A hidden value still fills the hero's or a row's place."""
    secret = jobtext.names_secret(job_label)
    lines = [jobtext.hide_named_values(redact(line)) for line in found if isinstance(line, str) and line]
    lines = [jobtext.HIDDEN if secret and not jobtext.is_money(line) else line for line in lines]
    parsed = [_value_and_rest(line) for line in lines]
    hero, label, rows = "", "", []
    if parsed and parsed[0][0] and len(parsed[0][0]) <= jobtext.RESULT_LIMITS["hero"]:
        hero = jobtext.hide_named(parsed[0][0], parsed[0][1], job_label)
        rest = parsed[0][1]
        label = cut(rest, jobtext.RESULT_LIMITS["label"]) if any(char.isalpha() for char in rest) else ""
        for value, rest in parsed[1:]:
            row_label = cut(rest, jobtext.RESULT_LIMITS["rowLabel"])
            if value and len(value) <= jobtext.RESULT_LIMITS["rowValue"] and row_label:
                rows.append({"label": row_label, "value": jobtext.hide_named(value, rest)})
    summary = f"Best found in {duration_words(stopped_at)}: " + "; ".join(lines) + "."
    return {"hero": hero, "label": label or clean_text(job_label, jobtext.RESULT_LIMITS["label"], lens=True),
            "rows": rows[:jobtext.RESULT_LIMITS["rows"]], "summary": cut(summary, jobtext.RESULT_LIMITS["summary"]),
            "sources": [], "checkedAt": wire_time(now), "confidence": "estimate", "private": False,
            "stoppedAt": stopped_at}


def lost_text(found):
    text = LOST_TEXT + (". Found: " + "; ".join(jobtext.hide_named_values(redact(line)) for line in found)
                        if found else "")
    return cut(text, FAILED_TEXT_MAX)


def duration_words(seconds):
    if seconds == 60:
        return "a minute"
    if seconds % 60 == 0:
        return f"{seconds // 60} minutes"
    return f"{seconds} seconds"


def chat_error(kind):
    """A chat `error` event's errorKind as a failed body (design §4.6). Fixed texts: no provider detail leaves."""
    if kind == "timeout":
        return {"code": "timeout", "text": "The model took too long"}
    if kind == "rate_limit":
        return {"code": "refused", "text": "The model provider is limiting the machine"}
    if kind == "refusal":
        return {"code": "refused", "text": "The model refused this job"}
    return {"code": "error", "text": "OpenClaw stopped with an error"}


def refusal_kind(exc):
    """How to read a refused request: "retry" (UNAVAILABLE, or retryable), "gone" (APPROVAL_NOT_FOUND, or a code that
    says not found, resolved or expired) or "invalid" (OpenClaw did not accept what was sent: the only kind that is a
    rejection, though for question.resolve it may also mean the record is no longer pending)."""
    code = (getattr(exc, "code", "") or "").upper()
    if getattr(exc, "retryable", False) or code in _RETRY_CODES:
        return "retry"
    if code in _GONE_CODES or any(word in code for word in ("NOT_FOUND", "RESOLVED", "EXPIRED")):
        return "gone"
    return "invalid"


def recorded_outcome(recorded, ours=()):
    """(outcome, by) for an approval whose resolve OpenClaw did not apply because another answer came first: what it
    recorded (allowed is approved). By aster only when the recorded decision is one of `ours` (a decision of Aster's
    that went out earlier and may have landed then); expired is by timeout, anything else by elsewhere. None for a
    record this bridge does not read."""
    outcome = {"allowed": "approved", "denied": "denied", "expired": "expired",
               "cancelled": "cancelled"}.get((recorded or {}).get("status"))
    if outcome is None:
        return None
    if recorded.get("decision") in ours:
        return outcome, "aster"
    return outcome, "timeout" if outcome == "expired" else "elsewhere"


def question_outcome(pending, record, ours=None):
    """(outcome, by) for an ask_user item OpenClaw no longer holds as pending, from its record: expired by timeout;
    answered: a question is answered, a confirm approved or denied when the answer is the option Approve or Decline
    would have sent; anything else is cancelled, by elsewhere. An answer is by aster only when it is `ours` (the answer
    of Aster's own resolve that went out earlier and may have landed then), else by elsewhere."""
    status = record.get("status") if isinstance(record, dict) else None
    if status == "expired":
        return "expired", "timeout"
    if status in ("answered", "resolved"):
        answers = record.get("answers") if isinstance(record.get("answers"), dict) else {}
        answers = answers.get("answers") if isinstance(answers.get("answers"), dict) else answers
        picked = answers.get(pending.question_ids[pending.index]) if pending.index < len(pending.question_ids) \
            else None
        by = "aster" if ours is not None and picked == [ours] else "elsewhere"
        if pending.kind == "question":
            return "answered", by
        if picked == [pending.approve_label]:
            return "approved", by
        if picked == [pending.deny_label]:
            return "denied", by
    return "cancelled", "elsewhere"


def halt_counts(value):
    """The counts of a stop not yet complete (state.json stopPending), or None when no stop is pending."""
    if value is True:  # saved before its first attempt
        return {"aborted": 0, "cronPaused": 0}
    if not isinstance(value, dict):
        return None
    return {name: value[name] if isinstance(value.get(name), int) and not isinstance(value.get(name), bool)
            and value[name] >= 0 else 0 for name in ("aborted", "cronPaused")}


def stop_keys(value):
    """The Aster sessions a stop or a revoke ended whose abort has not landed (state.json stopKeys)."""
    keys = {}
    for key, info in (value.items() if isinstance(value, dict) else ()):
        if isinstance(key, str) and key:
            info = info if isinstance(info, dict) else {}
            runs = info.get("runIds") if isinstance(info.get("runIds"), list) else []
            keys[key] = {"runIds": [run for run in runs if isinstance(run, str)][-20:],
                         "items": info.get("items") is not False}
    return keys


def stop_labels(value):
    """The session labels of jobs forgotten while their sessions.create's answer had not come (state.json stopLabels):
    their runs may be going under those labels, so each is looked up and stopped."""
    labels = [label for label in (value if isinstance(value, list) else ()) if isinstance(label, str) and label]
    return list(dict.fromkeys(labels))[-LABELS_KEPT:]


def money(amount):
    return f"${amount:.0f}" if float(amount).is_integer() else f"${amount:.2f}"


def wire_time(epoch):
    return jobtext.utc_ms(datetime.fromtimestamp(epoch, timezone.utc))


def records_in(payload):
    """The ask_user records in a question.list answer, or None when its shape is not one this bridge reads."""
    if isinstance(payload, dict) and not payload:
        return []  # nothing pending
    candidates = payload if isinstance(payload, list) else None
    if isinstance(payload, dict):
        for key in ("records", "questions", "items"):
            if isinstance(payload.get(key), list):
                candidates = payload[key]
                break
    if candidates is None:
        return None
    return [item for item in candidates
            if isinstance(item, dict) and isinstance(item.get("id"), str) and isinstance(item.get("questions"), list)]


def items_in(payload, *keys):
    """A list of objects under one of `keys` (or the payload itself when it is a list)."""
    if isinstance(payload, list):
        candidates = payload
    elif isinstance(payload, dict):
        candidates = next((payload[key] for key in keys if isinstance(payload.get(key), list)), [])
    else:
        candidates = []
    return [item for item in candidates if isinstance(item, dict)]


def item_session(item):
    """The session a listed approval or question record belongs to: its sessionKey, the PendingApprovalSnapshot's
    sourceSessionKey (snapshots carry no sessionKey), or its request's sessionKey; None when it names none."""
    request = item.get("request") if isinstance(item.get("request"), dict) else {}
    return next((key for key in (item.get("sessionKey"), item.get("sourceSessionKey"), request.get("sessionKey"))
                 if isinstance(key, str) and key), None)


def item_run(item):
    """The run a listed approval or question record belongs to (runId, or its request's), or None."""
    request = item.get("request") if isinstance(item.get("request"), dict) else {}
    return next((run for run in (item.get("runId"), request.get("runId")) if isinstance(run, str) and run), None)


def _value_and_rest(line):
    first, _, rest = line.partition(" ")
    first = first.rstrip(",;:")
    return (first, rest.strip()) if _VALUE.search(first) or first == jobtext.HIDDEN else (None, line)


def _due(now, when):
    return when is not None and now + EPSILON >= when


def _dt(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc)


def _tool_name(payload):
    data = payload.get("data") if isinstance(payload.get("data"), dict) else {}
    for source in (data, payload):
        for key in ("name", "tool", "toolName"):
            if isinstance(source.get(key), str) and source[key]:
                return source[key]
    return None


def _is_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


# -- the runtime ------------------------------------------------------------------------------------------------------

class OpenClawRuntime(Runtime):
    """Aster's jobs on the OpenClaw gateway, through a gateway.GatewayLink (or anything with its request, on_event,
    on_status, status, connected, accepting_jobs and hello surface).

    apply_page() only records what the phone asked; tick() does the gateway work, in one place and in order. lane.py
    may run apply_page() while a tick waits on the gateway, so a stop everything that lands mid-tick is checked again
    before every start, decision, approval, relay and message to a run: from then on the jobs it ends approve nothing
    (a recorded approve is sent as a deny), answer nothing, relay nothing and get no steer, wrap-up or repair turn, and
    no job starts. A stop that lands during a start's label lookup keeps sessions.create from going out; one that
    lands during sessions.create leaves that run unsubscribed and unannounced, and the stop aborts it (B6). run() calls
    tick() whenever an event or a page arrives, and at least every timing.tick seconds. tick(), lane_lost() and
    revoke() hold one lock, so the gateway work of one never interleaves with another's (lane.py calls the last two
    from its own loops); apply_page() and reconcile_halted() never wait, and stay outside it.
    """

    def __init__(self, gateway, state, *, emit, config, clock=time.time, timing=None):
        self.gateway, self.state, self.config = gateway, state, config
        self._emit = emit
        self.clock = clock
        self.timing = timing or RuntimeTiming()
        self.name = config.runtime  # "openclaw", or "standin" for the desk rehearsal (WIRE.md started.runtime)
        self.halted = state.halted
        self.jobs = {}  # the open jobs, in arrival order
        self._pace, self._feeds = {}, {}
        self._closed = deque(maxlen=HANDLED_MAX)
        self._closed_keys = deque(maxlen=HANDLED_MAX)
        self._handled = deque(maxlen=HANDLED_MAX)  # question records and approvals dealt with for good
        self._events = deque(maxlen=EVENTS_MAX)
        self._events_dropped = False
        self._orphans = deque(maxlen=ORPHANS_MAX)
        self._control = []  # ("stop_all", the jobs it ends) and ("resume", None), in the order they came
        # A stop whose gateway part has not all landed: its counts so far, and its one halted notice still to post.
        self._halt_due = halt_counts(state.extra.get("stopPending"))
        # Aster sessions a stop or a revoke ended whose abort has not landed: key -> {"runIds", "items"} ("items": its
        # open questions and approvals still need their no first). Aborted on every reconnect, halted or not.
        self._stop_keys = stop_keys(state.extra.get("stopKeys"))
        # Jobs forgotten while their sessions.create's answer had not come: their session labels, to look up and stop
        # (an unbound run, _keep_unbound). Looked up on every reconnect, halted or not.
        self._stop_labels = stop_labels(state.extra.get("stopLabels"))
        closed = state.extra.get("closedJobs")
        self._closed.extend(item for item in (closed if isinstance(closed, list) else []) if isinstance(item, str))
        self._next_question_poll = self._next_approval_poll = 0.0
        self._link_was_down = False
        self._retry_at = 0.0  # an incomplete stop sweep or cron re-enable is tried again from then on
        self._to_deny = []  # approvals past their time before they could be shown
        # The restart window: until lane.py hands over aster-api's halted flag (reconcile_halted, with its first inbox
        # reply) a stop_all may be the next thing it fetches, so no job starts, no recorded decision or steer goes and
        # nothing is allowed on the freedom setting. Cancels, denials and fail-closed answers still go.
        self._synced = False
        self._held = {}  # approval id -> (approval, kind hint, key): allows the restart window held, decided once synced
        self._page_stop = False  # the last page applied ended with a stop_all (after its last resume)
        self._odd_shape_logged = False
        self._logs = {}
        self._wake = asyncio.Event()
        self._lock = asyncio.Lock()  # tick, lane_lost and revoke never interleave: they act on the same open items
        self._task = None
        self._dirty = False
        now = clock()
        for job_id, record in state.jobs.items():
            job = JobRun.from_record(record)
            if job is None or job.job_id != job_id:
                log.warning("state.json job %s cannot be resumed: dropped", one_line(job_id)[:40])
                continue
            self._track(job)
            pace = self._pace[job_id]
            pace.step, pace.found = job.step, list(job.found)
            pace.take(now)  # already posted before the restart
            if job.started:
                job.needs_reconcile = True
                job.next_cost_poll = now + self.timing.cost_poll
        if self._halt_due is not None:  # a stop the restart interrupted: run it again (and a resume that followed it)
            self._control.append(("stop_all", set(self.jobs)))
            if not self.halted:
                self._control.append(("resume", None))
        gateway.on_event(self._on_gateway_event)
        gateway.on_status(self._on_gateway_status)

    # -- what lane.py calls --------------------------------------------------------------------------------------------

    async def apply_page(self, events):
        for event in order_page(events):
            self.apply(event)
            kind = event.get("type") if isinstance(event, dict) else None
            if kind in ("stop_all", "resume"):
                self._page_stop = kind == "stop_all"
        self._save()
        self._wake.set()

    def apply(self, event):
        """Record one down event (WIRE.md §9). The gateway work happens in tick()."""
        if not isinstance(event, dict):
            return
        kind, job_id = event.get("type"), event.get("jobId")
        body = event.get("body") if isinstance(event.get("body"), dict) else {}
        if kind == "job":
            self._take_job(job_id, body)
        elif kind == "stop_all":
            self.halted = True
            if self._halt_due is None:  # saved with the halt, so a restart before the stop runs still runs it
                self._halt_due = {"aborted": 0, "cronPaused": 0}
            if self._control and self._control[-1][0] == "stop_all":
                self._control[-1][1].update(self.jobs)  # two stops in a row are one
            else:
                self._control.append(("stop_all", set(self.jobs)))
        elif kind == "resume":
            self.halted = False
            self._control.append(("resume", None))
        elif kind in ("answer", "approve"):
            self._take_decision(self.jobs.get(job_id), kind, body)
        elif kind == "steer":
            self._take_steer(self.jobs.get(job_id), body, event.get("seq"))
        elif kind == "cancel":
            job = self.jobs.get(job_id)
            if job is not None:
                job.cancel_requested = True
        else:
            log.info("down event %s skipped: not a type this bridge knows", one_line(kind)[:40])
            return
        self._dirty = True

    def reconcile_halted(self, halted):
        """aster-api's halted flag from an inbox reply, after that reply's page went through apply_page(). The first
        one ends the restart window. A false flag that comes with a page whose last stop_all came after its last resume
        is not believed: aster-api read its flag before that page, so the stop stands (the next reply's flag counts)."""
        stale = self._page_stop and not halted
        self._page_stop = False
        self._synced = True
        if not stale and bool(halted) != self.halted:
            self.apply({"type": "stop_all" if halted else "resume", "jobId": None, "body": {}})
            self._save()
        self._wake.set()

    def heartbeat_fields(self):
        running = sum(1 for job in self.jobs.values() if job.started)
        return {"running": running, "queued": len(self.jobs) - running}

    @property
    def busy(self):
        return bool(self.jobs)

    async def revoke(self):
        """401 bridge_revoked (and unpair): answer every open confirm no and abort every Aster run; nothing is posted.
        A job whose sessions.create's answer never came is looked up by its session label first (its run may be going).
        A run whose abort does not land now (the gateway is down), or a label the gateway cannot look up yet, is kept
        in state.json, which forgetting the pairing keeps, and stopped once a runtime reaches the gateway again. It
        waits for a tick in progress (the same items)."""
        async with self._lock:
            await self._revoke()

    async def _revoke(self):
        for job in list(self.jobs.values()):
            if job.started:
                items_done = await self._end_pending(job, ("denied", "timeout"), ("cancelled", "timeout"), post=False)
                self._stop_keys[job.key] = {"runIds": list(job.run_ids[-20:]),
                                            "items": not (items_done and self._connected())}
            else:
                self._keep_unbound(job)
            self._close(job)
        if self._connected():  # each kept run stopped now (an unbound one found by its label first); kept if not
            await self._stop_kept()
        self._save()

    async def lane_lost(self):
        """aster-api out of reach for 60 s or more: every open confirm fails closed (B5); the resolved events wait in
        the outbox. lane.py calls it on every tick for as long as the lane stays down, so a confirm relayed during the
        same outage fails at the next call; a call with nothing to fail changes and saves nothing. It waits for a tick
        in progress, which may be sending the phone's decision for that same confirm."""
        async with self._lock:
            await self._lane_lost()

    async def _lane_lost(self):
        changed = False
        for job in list(self.jobs.values()):
            pending = job.pending
            if pending is not None and pending.kind == "confirm":
                changed = await self._end_pending(job, ("denied", "timeout"), None) or changed
        if changed or self._dirty:
            self._save()

    def start(self):
        if self._task is None or self._task.done():
            self._task = asyncio.get_running_loop().create_task(self.run())
        return self._task

    async def close(self):
        task, self._task = self._task, None
        if task is not None and not task.done():
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass

    async def run(self):
        while True:
            try:
                await self.tick()
            except Exception as exc:  # a daemon keeps going; the type names the problem, never job text
                log.warning("runtime tick failed: %s", type(exc).__name__)
            try:
                await asyncio.wait_for(self._wake.wait(), self.timing.tick)
            except asyncio.TimeoutError:
                pass
            self._wake.clear()

    async def tick(self):
        async with self._lock:
            await self._tick()

    async def _tick(self):
        await self._run_control()
        await self._process_events()
        if self._connected():
            await self._reconcile_jobs()
            await self._apply_requests()
            await self._start_jobs()
            await self._poll()
            await self._deadlines()
        else:
            await self._close_unstarted_cancels()
        self._post_progress()
        if self._dirty:
            self._save()

    # -- bookkeeping ---------------------------------------------------------------------------------------------------

    def _track(self, job):
        self.jobs[job.job_id] = job
        self._pace[job.job_id] = ProgressThrottle()
        self._feeds[job.job_id] = jobtext.TextFeed()

    def _take_job(self, job_id, body):
        if not isinstance(job_id, str) or job_id in self.jobs or job_id in self._closed:
            return
        kind = body.get("kind") if body.get("kind") in jobtext.KINDS else "other"
        number = body.get("no")
        self._track(JobRun(
            job_id=job_id, no=number if isinstance(number, int) and not isinstance(number, bool) else None,
            kind=kind, label=one_line(body.get("label")), understood=one_line(body.get("understood")),
            limits=limits_from(body.get("limits")) or kind_limits(kind), off_record=body.get("offRecord") is True,
            body=dict(body), queued_at=self.clock(), session_label=session_label(job_id, body.get("label"))))

    def _take_decision(self, job, kind, body):
        pending = job.pending if job is not None else None
        if pending is None or body.get("ref") != pending.ref or pending.decision is not None:
            log.info("decision for an item that is not open: ignored")
            return
        if kind == "answer" and pending.kind == "question":
            pending.decision = {"type": "answer", "choice": body.get("choice"), "label": body.get("label"),
                                "text": body.get("text")}
        elif kind == "approve" and pending.kind == "confirm":
            allow = body.get("decision") == "allow-once" and not body.get("voided") and not self.halted
            pending.decision = {"type": "approve", "decision": "allow-once" if allow else "deny"}
        else:
            log.info("%s for a %s: ignored", kind, pending.kind)

    def _take_steer(self, job, body, seq):
        if job is None:
            return
        limits = limits_from(body.get("limits"))
        if limits is None and body.get("extend") is True and not job.limits.get("extended"):
            limits = kind_limits(job.kind, extended=True)  # keep looking, once
        if limits is not None:
            job.limits = limits
        text = one_line(body.get("text"))
        if text:
            job.steers.append([seq if isinstance(seq, int) and not isinstance(seq, bool) else len(job.steers) + 1,
                               text])

    def _record(self, job):
        pace = self._pace.get(job.job_id)
        if pace is not None:
            job.step, job.found = pace.step, list(pace.found)
        return job.to_record()

    def _save(self):
        self.state.jobs = {job_id: self._record(job) for job_id, job in self.jobs.items()}
        self.state.halted = self.halted
        closed = list(self._closed)[-CLOSED_KEPT:]
        for name, value in (("stopPending", self._halt_due), ("stopKeys", self._stop_keys),
                            ("stopLabels", self._stop_labels), ("closedJobs", closed)):
            if value:
                self.state.extra[name] = copy.deepcopy(value)
            else:
                self.state.extra.pop(name, None)
        try:
            self.state.save()
        except OSError as exc:
            log.warning("state.json could not be saved: %s", type(exc).__name__)
        self._dirty = False

    def _post(self, job_id, kind, body):
        event = {"id": str(uuid.uuid4()), "jobId": job_id, "type": kind, "bridgeAt": wire_time(self.clock()),
                 "body": body}
        try:
            self._emit(event)
        except Exception as exc:
            log.warning("could not queue a %s event: %s", kind, type(exc).__name__)
        if kind != "progress":  # the outbox lives in state.json: saved with this tick, so a crash cannot lose it
            self._dirty = True

    def _close(self, job):
        job.closed = True
        self.jobs.pop(job.job_id, None)
        self._pace.pop(job.job_id, None)
        self._feeds.pop(job.job_id, None)
        self._logs.pop(job.job_id, None)
        self._closed.append(job.job_id)
        if job.key:
            self._closed_keys.append(job.key)
        self._dirty = True

    def _keep_unbound(self, job):
        """Before a job is forgotten unstarted: one whose sessions.create went out but whose answer never came may be
        running on OpenClaw, so its session label is kept (stopLabels) for the stop sweep to look up, answer its open
        items no and abort (_find_kept_labels). A job whose create never went out never reached OpenClaw."""
        if job.create_sent and not job.started and job.session_label and job.session_label not in self._stop_labels:
            self._stop_labels.append(job.session_label)
            self._dirty = True

    def _connected(self):
        return bool(getattr(self.gateway, "connected", False))

    def _stop_queued(self):
        """True while halted, or while a stop everything waits in the control queue (B6)."""
        return self.halted or any(action == "stop_all" for action, _ in self._control)

    def _ending(self, job):
        """True when a stop everything is due for this job: halted, or a queued stop_all that ends it (also when a
        resume came after it in the same page). Such a job approves nothing, answers nothing and relays nothing."""
        return self.halted or any(action == "stop_all" and job.job_id in ends for action, ends in self._control)

    def _hello(self, name):
        return bool(getattr(getattr(self.gateway, "hello", None), name, False))

    async def _call(self, method, params, timeout=None):
        if timeout is None:
            timeout = self.timing.resolve_timeout if method in RESOLVE_METHODS else self.timing.request_timeout
        return await self.gateway.request(method, params, timeout=timeout)

    async def _resolve(self, method, params):
        """One resolve or abort: "ok"; "gone", "invalid" or "retry" for a refusal (refusal_kind); "retry" when the
        gateway is not connected (nothing was sent); "unknown" when the reply never came (a timeout, or the connection
        dropped mid-call): it may have landed."""
        return (await self._resolve_reply(method, params))[0]

    async def _resolve_reply(self, method, params):
        """_resolve's outcome, with the reply's payload when there was one (else None)."""
        if not self._connected():
            return "retry", None
        try:
            payload = await self._call(method, params)
        except GatewayRefused as exc:
            kind = refusal_kind(exc)
            log.info("%s refused (%s): %s", method, kind, exc.code)
            return kind, None
        except GatewayError:
            return "unknown", None
        return "ok", payload

    async def _resolve_question(self, record_id, params):
        """question.resolve for one record (see _resolve): (outcome, record). QuestionResolveResult has no applied
        flag: a record that is no longer pending is refused, as INVALID_REQUEST, the code for an answer OpenClaw does
        not take too. So an "invalid" is checked with question.get (_check_question): "gone", with OpenClaw's record,
        when the record was answered, cancelled or expired meanwhile. The record is done with once it landed or is
        gone."""
        outcome, record = await self._resolve("question.resolve", params), None
        if outcome == "invalid":
            outcome, record = await self._check_question(record_id)
        if outcome in ("ok", "gone"):
            self._handled.append(record_id)
        return outcome, record

    async def _check_question(self, record_id):
        """("gone", record) when question.get shows the record is no longer pending, else ("invalid", None). Only that
        evidence closes an item: when question.get fails or reads oddly, a refused answer stays a rejection, so a
        confirm still gets its no, its re-open or its fail-closed time."""
        try:
            reply = await self._call("question.get", pk.question_get_params(record_id))
        except GatewayError as exc:
            log.info("question.get failed: %s", exc)
            return "invalid", None
        record = reply.get("question") if isinstance(reply, dict) else None
        if isinstance(record, dict) and record.get("status") in ("answered", "cancelled", "expired"):
            return "gone", record
        return "invalid", None

    def _job_by_key(self, key):
        return next((job for job in self.jobs.values() if job.key is not None and job.key == key), None)

    def _flush(self, job):
        pace = self._pace.get(job.job_id)
        body = pace.flush(self.clock()) if pace is not None else None
        if body:
            self._post(job.job_id, "progress", body)

    def _post_progress(self):
        now = self.clock()
        for job in list(self.jobs.values()):
            if job.closing or job.cancel_requested:
                continue
            body = self._pace[job.job_id].take(now)
            if body:
                self._post(job.job_id, "progress", body)

    def _log(self, job, text):
        count = self._logs.get(job.job_id, 0)
        if count < LOG_PER_JOB:
            self._logs[job.job_id] = count + 1
            self._post(job.job_id, "log", {"text": cut(one_line(text), 200)})

    # -- the gateway's events ------------------------------------------------------------------------------------------

    def _on_gateway_event(self, event):
        if len(self._events) == EVENTS_MAX:
            self._events_dropped = True  # the oldest goes now: the tick reads every run back from its session
        self._events.append(event)
        self._wake.set()

    def _on_gateway_status(self, status):
        if status == "down":
            self._link_was_down = True
        elif self._link_was_down:
            self._link_was_down = False
            self._retry_at = 0.0
            for job in self.jobs.values():
                if job.started:
                    job.needs_reconcile = True
        self._wake.set()

    async def _process_events(self):
        if self._events_dropped:  # events went while the tick was busy: a final among them is read back (_settle_row)
            self._events_dropped = False
            for job in self.jobs.values():
                if job.started:
                    job.needs_reconcile = True
        while self._events:
            event = self._events.popleft()
            try:
                await self._on_event(event.name, event.payload if isinstance(event.payload, dict) else {})
            except GatewayError as exc:
                log.info("gateway call while handling %s failed: %s", one_line(event.name)[:40], exc)

    async def _on_event(self, name, payload):
        if name in ("session.approval", "exec.approval.requested", "plugin.approval.requested"):
            await self._on_approval_event(name, payload)
            return
        if name.startswith("question."):
            self._next_question_poll = 0.0  # a question event: look now
            return
        if name not in RUN_EVENTS:
            return
        key = payload.get("sessionKey") or payload.get("key")
        run = payload.get("runId") if isinstance(payload.get("runId"), str) and payload.get("runId") else None
        if isinstance(key, str) and key:
            job = self._job_by_key(key)
            if job is None:
                if key not in self._closed_keys:
                    self._orphans.append((name, payload, key, run))
                return
        else:  # an AgentEvent names no session, only its run: matched by run id
            job = next((job for job in self.jobs.values() if run is not None and run in job.run_ids), None)
            tool = _tool_name(payload) if job is None and run is not None and name == "agent" else None
            if tool:  # kept small (the tool's name is all a step needs) until a job learns this run id
                self._orphans.append((name, {"runId": run, "stream": payload.get("stream"), "data": {"name": tool}},
                                      None, run))
            if job is None:
                return
        await self._job_event(job, name, payload)

    async def _job_event(self, job, name, payload):
        now = self.clock()
        message = payload.get("message") if isinstance(payload.get("message"), dict) else payload
        run = next((value for value in (payload.get("runId"), message.get("runId"))
                    if isinstance(value, str) and value), "?")
        learned = run not in job.run_ids
        if learned:
            job.run_ids.append(run)
        await self._run_event(job, name, payload, message, run, now)
        if learned and run != "?":  # agent events of this run that came before the job knew it
            for item in [item for item in self._orphans if item[2] is None and item[3] == run]:
                self._orphans.remove(item)
                if not job.closed:
                    await self._run_event(job, item[0], item[1], item[1], run, now)

    async def _run_event(self, job, name, payload, message, run, now):
        feed, pace = self._feeds[job.job_id], self._pace[job.job_id]
        if name == "chat":
            state = payload.get("state")
            if state in ("delta", "final", "aborted", "error") and job.yielded:
                job.yielded, self._dirty = False, True  # the run came back after its yield
            if state == "delta":
                self._markers(job, pace, feed.delta(run, payload.get("deltaText") or "",
                                               replace=payload.get("replace") is True), now)
            elif state == "final":
                text = message_text(payload.get("message"))
                if payload.get("yielded") is True:  # the run goes on (B12): its lines so far, nothing more
                    self._markers(job, pace, feed.delta(run, text, replace=True), now)
                    job.yielded, self._dirty = True, True
                else:
                    self._markers(job, pace, feed.final(run, text), now)
                    await self._final(job, text)
            elif state in ("aborted", "error"):
                feed.end(run)
                if not job.closing:
                    body = {"by": "elsewhere"} if state == "aborted" else chat_error(payload.get("errorKind"))
                    self._end(job, "cancelled" if state == "aborted" else "failed", body)
        elif name == "session.narration":
            self._markers(job, pace, feed.narration(run, payload.get("text") or ""), now)
        elif name == "session.message":  # the subscribed session's messages: progress from the agent's own, only
            if message.get("role") == "assistant":
                self._markers(job, pace, feed.narration(run, message_text(message)), now)
        elif name == "session.tool" or payload.get("stream") in (None, "tool"):
            tool = _tool_name(payload)
            if tool:
                pace.tool(tool, now)

    @staticmethod
    def _markers(job, pace, markers, now):
        """STEP and FOUND lines into the job's progress. Under a job label that names a secret (the phone shows it with
        them) a step hides each word with a digit, and a found line, a partial result and so the value, is hidden
        whole unless it is only an amount of money (S16)."""
        secret = jobtext.names_secret(job.label)
        for kind, text in markers:
            if kind == "step":
                pace.step_line(jobtext.hide_value_words(text, single_word=False) if secret else text, now)
            else:
                pace.found_line(jobtext.HIDDEN if secret and not jobtext.is_money(text) else text)

    def _end(self, job, kind, body):
        """A terminal event for an open job: the last progress, the open item ended, the event, closed."""
        self._flush(job)
        job.waiting = []
        if job.pending is not None:
            self._resolved(job, "cancelled", "elsewhere", relay=False)
        self._post(job.job_id, kind, body)
        self._close(job)

    async def _final(self, job, text):
        if job.closed or job.closing:
            return
        now = self.clock()
        job.final_text = text
        parsed = jobtext.parse_result(text, job_label=job.label, now=_dt(now),
                                      not_before=_dt(job.started_at) if job.started_at else None)
        if parsed.kind in ("result", "failed"):
            self._end(job, parsed.kind, parsed.body)
            return
        if self._ending(job):  # a stop ends this job: no new turn for it (B6)
            return
        if not job.repair_sent:  # no marker, or bad JSON: one repair turn (design §4.6)
            job.repair_sent, job.repair_deadline, self._dirty = True, now + self.timing.repair_wait, True
            try:
                await self._call("chat.send", pk.chat_send_params(job.key, jobtext.REPAIR_MESSAGE,
                                                                  f"{job.job_id}:repair"))
            except GatewayError as exc:
                log.info("repair turn not sent: %s", exc)
            return
        self._end(job, "result", jobtext.unsure_result(job.label, text, _dt(now)))

    # -- starting jobs -------------------------------------------------------------------------------------------------

    async def _start_jobs(self):
        if not self._synced or self._stop_queued() or not getattr(self.gateway, "accepting_jobs", False):
            return
        slots = self.config.max_jobs - sum(1 for job in self.jobs.values() if job.started)
        for job in list(self.jobs.values()):
            if self._stop_queued():  # a stop landed while the last job started: no more starts (B6)
                return
            if job.started or job.cancel_requested or job.closed:
                continue
            if slots <= 0:
                self._pace[job.job_id].set_waiting(True)
                continue
            if await self._start(job):
                slots -= 1
            elif not getattr(self.gateway, "accepting_jobs", False):
                return

    async def _start(self, job):
        """Adopt the job's session by label, or create it, once: sessions.create never goes out twice for one job
        (createSent is saved before it goes), since two runs would each ask their own confirm for the same send. A
        job whose create went out but whose session OpenClaw does not show is failed lost. True once the job has a
        session."""
        try:
            reply = await self._call("sessions.list", pk.sessions_list_params(label=job.session_label))
        except GatewayRefused as exc:  # no lookup by label on this gateway (a VM check, design §15): the active ones
            log.warning("sessions.list by label refused (%s): looking through the active sessions", exc)
            try:
                reply = await self._call("sessions.list", pk.sessions_list_params(
                    active_minutes=STOP_ACTIVE_MINUTES, limit=STOP_LIMIT))
            except GatewayRefused:
                reply = {}  # no lookup at all: created without one, and still only once
            except GatewayError as exc:
                log.info("job %s not started yet: %s", job.job_id, exc)
                return False
        except GatewayError as exc:
            log.info("job %s not started yet: %s", job.job_id, exc)
            return False
        if self._ending(job):  # a stop landed during the lookup: nothing starts (B6)
            return False
        row = next((item for item in items_in(reply, "sessions", "rows", "items")
                    if item.get("label") == job.session_label and isinstance(item.get("key"), str)), None)
        if row is not None:  # created before a restart that state.json never heard of: adopt it
            await self._bind(job, row["key"], row.get("sessionId"), None)
            if not self._ending(job):
                await self._settle_row(job, row, subscribe=False)
            return True
        if job.create_sent:  # it went out (then a crash, or no answer) and OpenClaw shows no such run: never twice
            self._end(job, "failed", {"code": "lost", "text": lost_text(self._pace[job.job_id].found)})
            return False
        if not getattr(self.gateway, "accepting_jobs", False):  # the gateway changed during the lookup
            return False
        incognito = job.off_record and self._hello("incognito")
        params = pk.sessions_create_params(job.session_label, jobtext.job_message(job.job_id, job.body or {}),
                                           job.job_id, incognito=incognito)
        job.create_sent = True
        self._save()  # write-ahead: from here on a crash cannot lead to a second create
        try:
            reply = await self._call("sessions.create", params, timeout=self.timing.create_timeout)
        except GatewayRefused as exc:
            self._end(job, "failed", {"code": "refused", "text": cut(
                f"OpenClaw could not start the job ({exc.code})", FAILED_TEXT_MAX)})
            return False
        except GatewayNotReady as exc:  # refused here, before anything went out: it may go out later
            job.create_sent, self._dirty = False, True
            log.info("job %s not started yet: %s", job.job_id, exc)
            return False
        except GatewayError as exc:  # dropped or no answer: it may have landed, so the next try only looks it up
            log.info("job %s not started yet: %s", job.job_id, exc)
            return False
        reply = reply if isinstance(reply, dict) else {}
        key = reply.get("key")
        if reply.get("ok") is False or reply.get("runStarted") is False or not isinstance(key, str) or not key:
            error = reply.get("runError") if isinstance(reply.get("runError"), dict) else {}
            code = clean_text(error.get("code"), 40)
            self._end(job, "failed", {"code": "refused", "text": cut(
                "OpenClaw could not start the job" + (f" ({code})" if code else ""), FAILED_TEXT_MAX)})
            return False
        await self._bind(job, key, reply.get("sessionId"), reply.get("runId"))
        return True

    async def _bind(self, job, key, session_id, run_id):
        now = self.clock()
        job.key, job.started_at, job.body = key, now, None  # his words and the request go (B16)
        job.session_id = session_id if isinstance(session_id, str) else None
        if isinstance(run_id, str):
            job.run_ids.append(run_id)
        job.next_cost_poll = now + self.timing.cost_poll
        self._pace[job.job_id].set_waiting(False)
        self._dirty = True
        if self._ending(job):  # created as a stop landed: the stop aborts this run, and nothing more goes to it (B6)
            return
        replay = await self._subscribe(job)
        self._post(job.job_id, "started", {"runtime": self.name, "sessionLabel": job.session_label})
        for item in [item for item in self._orphans if item[2] == key or (item[2] is None and item[3] in job.run_ids)]:
            if item in self._orphans:
                self._orphans.remove(item)
                if not job.closed:
                    await self._job_event(job, item[0], item[1])
        await self._replay_approvals(job, replay)  # after started: the phone has the job before its first item
        await self._send_steers(job)

    async def _subscribe(self, job):
        """sessions.messages.subscribe with approvals. Its reply is the SessionApprovalReplay, "the authoritative
        pending approval set" of the session and its descendants: those approvals are returned for
        _replay_approvals (one raised while the bridge was away is not sent again as an event). [] without one."""
        try:
            reply = await self._call("sessions.messages.subscribe", pk.sessions_subscribe_params(job.key))
        except GatewayError as exc:
            log.warning("job %s: no subscription (%s)", job.job_id, exc)
            return []
        return items_in(reply.get("approvals") if isinstance(reply, dict) else None)

    async def _replay_approvals(self, job, approvals):
        """The approvals pending when the job's session was subscribed, each as if it had just been raised (an id
        already handled, relayed or waiting is skipped there)."""
        for approval in approvals:
            if job.closed or job.closing:
                return
            if approval.get("status") in (None, "pending"):
                await self._on_approval(approval, None, job.key)

    async def _send_steers(self, job):
        while job.steers and job.started and not job.closed and not self._ending(job):  # B6: none after a stop
            seq, text = job.steers[0]
            try:
                await self._call("chat.send", pk.chat_send_params(job.key, jobtext.steer_message(text),
                                                                  f"{job.job_id}:steer:{seq}", queue_mode="steer"))
            except GatewayRefused as exc:
                log.info("steer refused: %s", exc)
            except GatewayError:
                return
            job.steers.pop(0)
            self._dirty = True

    # -- reconnects and restarts ---------------------------------------------------------------------------------------

    async def _reconcile_jobs(self):
        for job in list(self.jobs.values()):
            if not job.needs_reconcile or not job.started or job.closed:
                continue
            try:
                row = await self._session_row(job)
            except GatewayRefused as exc:  # no lookup by label: subscribe again and read the history
                log.warning("sessions.list by label refused (%s)", exc)
                job.needs_reconcile = False
                await self._settle_row(job, {"key": job.key, "status": None}, subscribe=True)
                continue
            except GatewayError as exc:
                log.info("job %s not reconciled yet: %s", job.job_id, exc)
                return
            job.needs_reconcile = False
            await self._settle_row(job, row, subscribe=True)

    async def _session_row(self, job):
        """The job's session row, or None: from sessions.list {label}, by the job's key first, then by its label (how
        labels are matched or normalised is not in the schema); when that shows none, from the active sessions by key.
        A refused label lookup raises GatewayRefused; a refused active list reads as no row."""
        reply = await self._call("sessions.list", pk.sessions_list_params(label=job.session_label))
        rows = items_in(reply, "sessions", "rows", "items")
        row = next((item for item in rows if item.get("key") == job.key), None) \
            or next((item for item in rows if item.get("label") == job.session_label), None)
        if row is not None:
            return row
        try:
            reply = await self._call("sessions.list", pk.sessions_list_params(active_minutes=STOP_ACTIVE_MINUTES,
                                                                              limit=STOP_LIMIT))
        except GatewayRefused:
            return None
        return next((item for item in items_in(reply, "sessions", "rows", "items") if item.get("key") == job.key),
                    None)

    async def _settle_row(self, job, row, *, subscribe):
        """After a reconnect, a restart or an adoption: what became of the job's session."""
        if row is None:  # the gateway restarted, or the VM rebooted: the session is gone
            self._end(job, "failed", {"code": "lost", "text": lost_text(self._pace[job.job_id].found)})
            return
        if row.get("status") in LOST:
            if not await self._history_result(job):
                self._end(job, "failed", {"code": "lost", "text": lost_text(self._pace[job.job_id].found)})
            return
        if subscribe:
            await self._replay_approvals(job, await self._subscribe(job))
        if row.get("status") in DONE or row.get("status") is None:  # it ended while the bridge was away (or the row
            await self._rescue_final(job)  # says nothing): read its last answer; a status not known here waits

    async def _rescue_final(self, job):
        """The run ended (its session row is not running or queued) but its final never reached the bridge (design
        §4.3: a missed final, a lost subscription). Unless the job is asking him, or its last final was a yield (B12),
        read the run's last answer from chat.history: an ASTER_RESULT closes the job; a final without one gets the one
        repair turn, whose answer the next read takes. The questions are looked at first: a run that ended its turn to
        ask him is waiting for him, not finished."""
        if job.closed or job.closing or job.pending is not None or job.waiting or job.yielded:
            return
        await self._poll_questions()
        if job.closed or job.pending is not None:
            return
        await self._history_result(job, repair=not job.repair_sent)

    async def _history_result(self, job, repair=False):
        """The run's last assistant message from chat.history as the job's result. True when the job closed."""
        try:
            payload = await self._call("chat.history", pk.chat_history_params(job.key, limit=HISTORY_LIMIT))
        except GatewayError as exc:
            log.info("job %s: no history (%s)", job.job_id, exc)
            return False
        if isinstance(payload, dict) and payload.get("inFlightRun"):
            return False
        messages = items_in(payload, "messages", "items")
        last = next((item for item in reversed(messages) if item.get("role") == "assistant"), None)
        text = message_text(last) if last is not None else ""
        if not text or last.get("yielded") is True:  # a yield is not the end of the run (B12)
            return False
        now = self.clock()
        parsed = jobtext.parse_result(text, job_label=job.label, now=_dt(now),
                                      not_before=_dt(job.started_at) if job.started_at else None)
        if parsed.kind in ("result", "failed"):
            self._end(job, parsed.kind, parsed.body)
            return True
        if repair:
            await self._final(job, text)
        return job.closed

    # -- what the phone decided ----------------------------------------------------------------------------------------

    async def _apply_requests(self):
        while self._to_deny:
            approval_id, kind = self._to_deny[0]
            if (await self._resolve_approval(approval_id, kind, "deny"))[0] in ("retry", "unknown"):
                break
            self._to_deny.pop(0)
        if self._synced and self._held:  # what the restart window held: every check again (a stop, the gateway)
            held, self._held = self._held, {}
            for approval, hint, key in held.values():
                await self._on_approval(approval, hint, key)
        for job in list(self.jobs.values()):
            if job.closed:
                continue
            if job.cancel_requested:
                await self._cancel(job)
                continue
            if self._ending(job):  # a stop landed after the decision was recorded: the stop wins (B6)
                pending = job.pending
                if pending is not None and pending.kind == "confirm" and pending.decision is not None:
                    await self._end_pending(job, ("denied", "timeout"), None, deny_waiting=False)
                continue
            if not self._synced:  # the restart window: a stop may be the next thing the lane fetches
                continue
            if job.pending is not None and job.pending.decision is not None:
                await self._apply_decision(job)
            if job.steers and job.started:
                await self._send_steers(job)

    async def _close_unstarted_cancels(self):
        for job in list(self.jobs.values()):
            if job.cancel_requested and not job.started:
                await self._cancel(job)

    async def _cancel(self, job):
        """His cancel: the open item ended (a confirm answered no), the run aborted, then cancelled. A job whose
        create's answer never came is cancelled at once, its label kept for the stop sweep (_keep_unbound)."""
        if job.started:
            if not await self._end_pending(job, ("denied", "aster"), ("cancelled", "aster")):
                return
            if not await self._abort(job):
                return
        else:
            self._keep_unbound(job)
        self._post(job.job_id, "cancelled", {"by": "aster"})
        self._close(job)

    async def _apply_decision(self, job):
        """Send the phone's decision for the job's open item, then report how it went (WIRE.md §8 resolved).

        A decision is marked sent in state.json before it goes out (write-ahead), and stays so when its reply never came
        (a timeout, a dropped connection, a crash): it is tried again, and a retry refused because the item is gone
        means the first one landed, unless OpenClaw's record says otherwise (an ask_user record answered with another
        answer, or expired; an approval recorded with another decision): then that is reported. Only a refusal of what
        was sent ("invalid") is a rejection, which opens the item again (S24); "gone" for a decision that never went
        out means answered elsewhere or expired."""
        pending, decision = job.pending, job.pending.decision
        prior = pending.sent
        if pending.source != "ask_user":
            allow = decision["decision"] == "allow-once"
            self._write_ahead(pending)
            outcome, recorded = await self._resolve_approval(pending.record_id, pending.source,
                                                             "allow-once" if allow else "deny")
            self._report_decision(job, outcome, "approved" if allow else "denied", landed_before=prior,
                                  recorded=recorded)
            return
        if decision["type"] == "answer":
            value = self._answer_value(pending, decision)
            outcome = "answered"
        else:
            allow = decision["decision"] == "allow-once"
            value = pending.approve_label if allow else pending.deny_label
            outcome = "approved" if allow else "denied"
        if not value:
            pending.decision = None
            return
        answers = dict(pending.answers)
        answers[pending.question_ids[pending.index]] = [value]
        if pending.index + 1 < len(pending.question_ids):  # the record's next question, before one resolve
            self._post(job.job_id, "resolved", {"ref": pending.ref, "outcome": outcome, "by": "aster"})
            job.pending = None
            self._relay_question(job, pending.record_id, pending.questions, pending.index + 1, answers,
                                 pending.expires_at)
            return
        self._write_ahead(pending)
        result, record = await self._resolve_question(pending.record_id,
                                                      pk.question_answer_params(pending.record_id, answers))
        self._report_decision(job, result, outcome, landed_before=prior, recorded=record, sent=value)

    def _write_ahead(self, pending):
        """Mark the decision sent, and save, before it goes out: a crash right after OpenClaw applied it is then read
        as it landed, never as "answered elsewhere". Not connected, nothing goes out, so nothing is marked."""
        if self._connected() and not pending.sent:
            pending.sent = True
            self._save()

    def _report_decision(self, job, result, outcome, *, landed_before=False, recorded=None, sent=None):
        """Report how a decision's resolve went (see _apply_decision); `outcome`: answered, approved or denied.
        `landed_before`: this decision went out on an earlier try (or before a crash) and may have landed then.
        `recorded`: what OpenClaw recorded when it did not apply this resolve (another answer came first; for an
        ask_user record, question.get's record). `sent`: the answer an ask_user resolve carried for the item."""
        pending = job.pending
        if pending is None:  # ended meanwhile: the lock keeps lane_lost and revoke out, so this is only a guard
            return
        if result == "retry":  # nothing went out, or OpenClaw said try again: it did not land this time
            pending.sent, self._dirty = landed_before, True
            return
        if result == "unknown":  # it may have landed: still marked sent, and sent again on the next tick
            pending.sent, self._dirty = True, True
            return
        if pending.source != "ask_user" and result == "gone" and recorded is not None:
            ours = {(pending.decision or {}).get("decision")} if landed_before else set()
            told = recorded_outcome(recorded, ours)
            if told is not None:  # the phone hears what OpenClaw recorded, never an answer it did not apply
                self._resolved(job, *told)
                return
        if pending.source == "ask_user" and result == "gone" and recorded is not None:
            # question.get: what happened to the record. Aster's own answer only when the record holds the answer an
            # earlier try of this decision sent (it landed then); another answer, or an expiry, is what he hears
            self._resolved(job, *question_outcome(pending, recorded, sent if landed_before else None))
        elif result == "ok" or (result == "gone" and landed_before):
            self._resolved(job, outcome, "aster")
        elif result == "gone":  # answered elsewhere, or expired, before the decision reached it
            self._resolved(job, *(("expired", "timeout") if _due(self.clock(), pending.expires_at)
                                  else ("cancelled", "elsewhere")))
        else:  # OpenClaw refused what was sent: the item opens again with the same ref (S24)
            self._post(job.job_id, "resolved", {"ref": pending.ref, "outcome": "rejected", "by": "aster"})
            pending.decision, pending.sent, self._dirty = None, False, True

    @staticmethod
    def _answer_value(pending, decision):
        """OpenClaw's own label for a choice, the label his words name (any of the question's options, shown or
        not), or his words as the free-text answer."""
        choice, text, label = decision.get("choice"), decision.get("text"), decision.get("label")
        if isinstance(choice, int) and not isinstance(choice, bool) and 1 <= choice <= len(pending.labels):
            return pending.labels[choice - 1]
        every = pending.labels + (option_labels(pending.questions[pending.index])
                                  if pending.index < len(pending.questions) else [])
        for said in (text, label):
            spoken = one_line(said)
            if spoken:
                match = next((item for item in every if norm_label(item) == norm_label(spoken)), None)
                if match or said is text:
                    return match or cut(spoken, 300)
        return None

    def _resolved(self, job, outcome, by, *, relay=True):
        """Post resolved for the job's open item, close the item, let the clock run again, then relay the next."""
        pending, now = job.pending, self.clock()
        self._post(job.job_id, "resolved", {"ref": pending.ref, "outcome": outcome, "by": by})
        job.pending = None
        job.unpause(now)
        self._dirty = True
        while relay and job.waiting and job.pending is None and not self._ending(job):
            item = job.waiting.pop(0)
            self._relay_approval(job, item["id"], item["kind"], item["fields"], item.get("expiresAtMs"),
                                 item.get("seenAt"))

    async def _end_pending(self, job, confirm, question, *, post=True, deny_waiting=True):
        """End the job's open item for a stop, a cancel, a revoke or a timeout: a confirm is answered no (B5), a
        question cancelled. With deny_waiting, approvals waiting behind it are denied too (a timeout keeps them: they
        come next). False while the gateway cannot be reached (the item stays open)."""
        pending = job.pending
        for item in list(job.waiting) if deny_waiting else []:
            if (await self._resolve_approval(item["id"], item["kind"], "deny"))[0] not in ("retry", "unknown"):
                job.waiting.remove(item)
        if pending is None:
            return True
        if pending.kind == "question" and question is None:
            return True
        told = None
        if pending.source != "ask_user":
            result, recorded = await self._resolve_approval(pending.record_id, pending.source, "deny")
            if result in ("retry", "unknown"):
                return False
            if recorded is not None:  # another answer came first: say what OpenClaw recorded, not our deny
                earlier = (pending.decision or {}).get("decision") if pending.sent else None
                told = recorded_outcome(recorded, {earlier} - {None})
        else:
            cancel = pk.question_cancel_params(pending.record_id)
            params = cancel
            if pending.kind == "confirm":
                answers = dict(pending.answers)
                answers[pending.question_ids[pending.index]] = [pending.deny_label or "Don't"]
                if len(answers) == len(pending.question_ids):
                    params = pk.question_answer_params(pending.record_id, answers)
            result, record = await self._resolve_question(pending.record_id, params)
            if result == "invalid" and params is not cancel:  # its no was not taken: cancel the record instead
                result, record = await self._resolve_question(pending.record_id, cancel)
            if result in ("retry", "unknown"):  # tried again later; a retry refused as gone counts as done
                return False
            if result == "invalid":  # OpenClaw takes neither its no nor a cancel: nothing more to try
                self._handled.append(pending.record_id)
            if record is not None:  # answered, cancelled or expired meanwhile (question.get): say what happened
                told = question_outcome(pending, record)
        outcome, by = told or (confirm if pending.kind == "confirm" else question)
        if post:
            self._resolved(job, outcome, by)
        else:
            job.pending = None
        return True

    async def _resolve_approval(self, approval_id, kind, decision):
        """approval.resolve (see _resolve): (outcome, recorded). OpenClaw answers every contender with the first
        answer's canonical record (ApprovalResolveResult {applied, approval}); applied false means another answer came
        first, so the outcome is "gone" and `recorded` is that record ({"status", "decision"}). The approval is done
        with once it landed or is gone, and a deny OpenClaw will not take leaves nothing more to try; a refused
        allow-once is not (the item opens again)."""
        outcome, payload = await self._resolve_reply("approval.resolve",
                                                     pk.approval_resolve_params(approval_id, kind, decision))
        recorded = None
        if outcome == "ok" and isinstance(payload, dict) and payload.get("applied") is False:
            snapshot = payload.get("approval") if isinstance(payload.get("approval"), dict) else {}
            outcome, recorded = "gone", {"status": snapshot.get("status"), "decision": snapshot.get("decision")}
            log.info("approval.resolve not applied: OpenClaw had recorded %s", one_line(recorded["status"])[:20])
        if outcome in ("ok", "gone") or (outcome == "invalid" and decision == "deny"):
            self._handled.append(approval_id)
        return outcome, recorded

    async def _abort(self, job):
        """sessions.abort for the job's run. True once it is done (no active run, or refused as gone or invalid)."""
        job.closing = True
        if await self._resolve("sessions.abort", pk.sessions_abort_params(job.key)) in ("retry", "unknown"):
            job.closing = False
            return False
        return True

    # -- questions -----------------------------------------------------------------------------------------------------

    async def _poll(self):
        now = self.clock()
        running = [job for job in self.jobs.values() if job.started and not job.closed]
        if running and _due(now, self._next_question_poll):
            self._next_question_poll = now + self.timing.question_poll
            await self._poll_questions()
        if running and _due(now, self._next_approval_poll):
            self._next_approval_poll = now + self.timing.approval_poll
            await self._poll_approvals()
        for job in running:
            if not job.closed and _due(now, job.next_cost_poll):
                job.next_cost_poll = now + self.timing.cost_poll
                await self._poll_cost(job)

    def _job_for(self, item):
        """The open job a listed question record or approval belongs to: by its session (item_session), else by its
        run id among the job's runs; None for anyone else's (OpenClaw's own channel answers those)."""
        job = self._job_by_key(item_session(item))
        if job is not None:
            return job
        run = item_run(item)
        return next((job for job in self.jobs.values() if run is not None and run in job.run_ids), None)

    async def _poll_questions(self):
        try:
            records = records_in(await self._call("question.list", pk.question_list_params()))
        except GatewayError as exc:
            log.info("question.list failed: %s", exc)
            return
        if records is None:
            if not self._odd_shape_logged:
                self._odd_shape_logged = True
                log.warning("question.list answered in a shape this bridge does not read")
            return
        pending_ids, now = set(), self.clock()
        for record in records:
            if record.get("status") not in (None, "pending"):
                continue
            pending_ids.add(record["id"])
            job = self._job_for(record)
            if job is None or record["id"] in self._handled or job.closing or job.cancel_requested \
                    or self._ending(job):  # a job a stop ends relays nothing; the stop cancels its questions
                continue
            if is_secret(record):  # never relayed, never answered: cancelled at once with a notice (S16)
                await self._cancel_secret(job, record)
                continue
            if job.pending is not None and job.pending.record_id == record["id"]:
                continue  # on the phone: its own deadline runs in _deadlines
            questions = [item for item in record["questions"] if isinstance(item, dict)][:3]
            if not questions:
                self._handled.append(record["id"])
                continue
            # a credential asked for without isSecret, or a question whose card would show one: never relayed (S16), and
            # fails closed
            if asks_secret(questions) or any(names_a_secret(item) for item in questions):
                if await self._fail_record(record, questions):  # a yes/no gets its no, anything else is cancelled
                    job.seen.pop(record["id"], None)
                    self._post(job.job_id, "notice", {"code": "secret_requested", "header": None, "aborted": None,
                                                      "cronPaused": None})
                continue
            if any(payment_question(item) for item in questions):  # payments are parked: no at once, never relayed
                if await self._fail_record(record, questions):
                    job.seen.pop(record["id"], None)
                    self._post(job.job_id, "notice", {"code": "payment_denied", "header": None, "aborted": None,
                                                      "cronPaused": None})
                continue
            if any(confirm_plan(item) is None and plain_payment(item) for item in questions):
                # a plain choice about paying, which nothing could answer on the phone: cancelled at once, the run told
                if await self._fail_record(record, questions):
                    job.seen.pop(record["id"], None)
                    self._post(job.job_id, "notice", {"code": "payment_denied", "header": None, "aborted": None,
                                                      "cronPaused": None})
                    await self._steer_once(job, jobtext.PAYMENT_MESSAGE, f"{job.job_id}:payment:{record['id']}")
                continue
            unshown = next((reason for reason in map(unshown_send, questions) if reason), None)
            if unshown:  # a send or post the phone cannot show whole: "Don't" at once, never relayed, the run told why
                if await self._fail_record(record, questions):
                    job.seen.pop(record["id"], None)
                    await self._tell_unshown(job, unshown, record["id"])
                continue
            seen = job.seen.get(record["id"])
            if seen is None:  # the 120 s run from when the bridge first saw it, even while it waits (WIRE.md §8)
                seen = job.seen[record["id"]] = now
                self._dirty = True
            expires = record.get("expiresAtMs")
            expires_at = expires / 1000 if _is_number(expires) else seen + self.timing.default_expiry
            acting = any(confirm_plan(item) is not None for item in questions)
            if not getattr(self.gateway, "accepting_jobs", False):  # incompatible: a confirm gets its no, none relays
                if acting and await self._fail_record(record, questions):
                    job.seen.pop(record["id"], None)
                continue
            if _due(now, self._fail_closed_at(expires_at, seen) if acting
                    else expires_at - self.timing.expiry_margin):
                if not acting:  # a plain question past its time: OpenClaw's own expiry ends it
                    self._handled.append(record["id"])
                    job.seen.pop(record["id"], None)
                elif await self._fail_record(record, questions):  # a confirm never shown: answered no (B5)
                    job.seen.pop(record["id"], None)
                continue
            if job.pending is None:
                job.seen.pop(record["id"], None)
                self._relay_question(job, record["id"], questions, 0, {}, expires_at, seen_at=seen)
        for job in list(self.jobs.values()):
            for record_id in [record_id for record_id in job.seen if record_id not in pending_ids]:
                del job.seen[record_id]  # answered, expired or withdrawn before it was relayed
                self._dirty = True
            pending = job.pending
            if pending is None or pending.source != "ask_user" or pending.decision is not None:
                continue
            if pending.record_id in pending_ids:
                if pending.kind == "question" and _due(now, (pending.expires_at or now) + self.timing.question_grace):
                    await self._end_pending(job, None, ("expired", "timeout"), deny_waiting=False)
                continue
            listed = next((item for item in records if item["id"] == pending.record_id), {})
            if listed.get("status") is None and _due(now, pending.expires_at):
                self._resolved(job, "expired", "timeout")
            else:  # answered (a confirm: approved or denied by its answer), cancelled or expired, elsewhere
                self._resolved(job, *question_outcome(pending, listed))
            self._handled.append(pending.record_id)

    async def _cancel_secret(self, job, record):
        if (await self._resolve_question(record["id"], pk.question_cancel_params(record["id"])))[0] \
                in ("retry", "unknown"):
            return  # tried again on the next poll
        self._handled.append(record["id"])
        self._post(job.job_id, "notice", {"code": "secret_requested", "header": secret_name(record), "aborted": None,
                                          "cronPaused": None})

    async def _steer_once(self, job, message, key):
        """One steer the run can act on (its idempotency key `key`), never to a job a stop ends (B6) nor on a gateway the
        bridge takes no jobs on."""
        if self._ending(job) or not job.key or not getattr(self.gateway, "accepting_jobs", False):
            return
        try:
            await self._call("chat.send", pk.chat_send_params(job.key, message, key, queue_mode="steer"))
        except GatewayError as exc:
            log.info("steer not sent: %s", exc)

    async def _tell_unshown(self, job, reason, item_id, excess=None):
        """After a send or a post was answered "Don't" (or denied) because the phone could not show it whole (WIRE.md
        section 8): a line for the Jobs detail, and a steer the run can act on (jobtext.UNSHOWN_MESSAGES: shorten it,
        ask in rule 2's form, or leave it for Casey; for an exec's command, by how much), one per item (its idempotency
        key), never to a job a stop ends (B6) nor on a gateway the bridge takes no jobs on."""
        self._log(job, UNSHOWN_LOGS[reason])
        if self._ending(job) or not job.key or not getattr(self.gateway, "accepting_jobs", False):
            return
        message = jobtext.UNSHOWN_MESSAGES[reason]
        message = message.format(excess=excess) if reason == "command" else message
        try:
            await self._call("chat.send", pk.chat_send_params(job.key, message, f"{job.job_id}:unshown:{item_id}",
                                                              queue_mode="steer"))
        except GatewayError as exc:
            log.info("send-too-long notice not sent: %s", exc)

    async def _fail_record(self, record, questions):
        """Fail closed for an ask_user record that is not on the phone (B5): one confirm is answered with its no
        ("Don't"), a record of several questions is cancelled (as is a confirm whose no OpenClaw does not take, and a
        secret question, which Aster never answers). True once OpenClaw has it, or no longer has the record; False
        while that is not known (tried on the next poll)."""
        cancel = pk.question_cancel_params(record["id"])
        plan = confirm_plan(questions[0]) if len(questions) == 1 and not is_secret(record) else None
        params = (pk.question_answer_params(record["id"], {question_ids(questions)[0]: [plan.deny]})
                  if plan is not None else cancel)
        result = (await self._resolve_question(record["id"], params))[0]
        if result == "invalid" and params is not cancel:
            result = (await self._resolve_question(record["id"], cancel))[0]
        if result in ("retry", "unknown"):
            return False
        self._handled.append(record["id"])
        return True

    def _fail_closed_at(self, expires_at, seen_at):
        """A confirm's fail-closed time (B5): OpenClaw's expiry less the margin, or 120 s after the bridge saw it."""
        return min(expires_at - self.timing.expiry_margin, seen_at + self.timing.confirm_window)

    def _relay_question(self, job, record_id, questions, index, answers, expires_at, seen_at=None):
        """Put one question of an ask_user record on the phone: a question, or a confirm (B5). `seen_at` is when the
        bridge first saw the record (the first question's 120 s count from then); later questions count from now."""
        question, now = questions[index], self.clock()
        plan = confirm_plan(question)
        item = PendingItem(ref="", kind="question", source="ask_user", record_id=record_id,
                           question_ids=question_ids(questions), questions=questions, index=index, answers=answers,
                           seen_at=now if seen_at is None else seen_at, expires_at=expires_at)
        if plan is None:
            item.ref = "q_" + secrets.token_hex(6)
            body, item.labels = question_body(item.ref, question, expires_at)
            kind = "question"
        else:
            item.kind, item.ref = "confirm", "c_" + secrets.token_hex(6)
            item.approve_label, item.deny_label = plan.approve, plan.deny
            item.deadline = self._fail_closed_at(expires_at, item.seen_at)
            body = dict({"ref": item.ref}, **ask_user_confirm(question, plan), source="ask_user",
                        expiresAt=wire_time(item.deadline))
            kind = "confirm"
        job.pending = item
        job.pause(now)
        self._dirty = True
        self._post(job.job_id, kind, body)

    # -- approvals -----------------------------------------------------------------------------------------------------

    async def _poll_approvals(self):
        for method, kind in (("exec.approval.list", "exec"), ("plugin.approval.list", "plugin")):
            try:
                reply = await self._call(method, {})
            except GatewayError as exc:
                log.info("%s failed: %s", method, exc)
                continue
            for item in items_in(reply, "approvals", "items", "requests"):
                job = self._job_for(item)  # sessionKey, sourceSessionKey, request.sessionKey, or its run
                if item.get("status") in (None, "pending") and job is not None:
                    await self._on_approval(item, kind, job.key)

    async def _on_approval_event(self, name, payload):
        approval = payload.get("approval") if isinstance(payload.get("approval"), dict) else payload
        job = self._job_by_key(payload.get("sessionKey")) or self._job_for(approval)  # the event's audience first
        key = job.key if job is not None else None
        hint = "exec" if name.startswith("exec.") else "plugin" if name.startswith("plugin.") else None
        if payload.get("phase") == "terminal" or approval.get("status") not in (None, "pending"):
            self._approval_gone(approval)
            return
        await self._on_approval(approval, hint, key)

    def _approval_gone(self, approval):
        approval_id = approval.get("id")
        for job in list(self.jobs.values()):
            job.waiting = [item for item in job.waiting if item["id"] != approval_id]
            pending = job.pending
            if pending is not None and pending.source != "ask_user" and pending.record_id == approval_id \
                    and pending.decision is None:
                status = approval.get("status")
                outcome = {"approved": "approved", "allowed": "approved", "denied": "denied",
                           "expired": "expired"}.get(status, "cancelled")
                self._resolved(job, outcome, "timeout" if outcome == "expired" else "elsewhere")
                self._handled.append(approval_id)

    async def _on_approval(self, approval, hint, key):
        approval_id = approval.get("id")
        if not isinstance(approval_id, str) or approval_id in self._handled:
            return
        job = self._job_by_key(key) if isinstance(key, str) else None
        if job is None or job.closing or job.cancel_requested:
            return  # not an Aster job: OpenClaw's own channel (Control UI, Telegram) answers it
        if (job.pending is not None and job.pending.record_id == approval_id) \
                or any(item["id"] == approval_id for item in job.waiting):
            return
        presentation = approval.get("presentation") if isinstance(approval.get("presentation"), dict) else {}
        kind = presentation.get("kind") if presentation.get("kind") in APPROVAL_KINDS else hint
        if kind not in APPROVAL_KINDS:
            log.info("approval of an unknown kind left to OpenClaw's own channel")
            return
        if self._ending(job) or not getattr(self.gateway, "accepting_jobs", False):
            # a stop is due (B6), or the gateway is one the bridge takes no jobs on, whose labels it does not trust
            # either: nothing is allowed or relayed, only denied
            await self._resolve_approval(approval_id, kind, "deny")
            return
        plan = approval_plan(presentation, kind, self.config.exec_mode)
        if plan[0] == "allow" and not self._synced:  # the restart window: held, and decided again once synced (an
            self._held[approval_id] = (approval, hint, key)  # event-only approval is never offered again)
            while len(self._held) > HELD_MAX:
                self._held.pop(next(iter(self._held)))
            return
        if plan[0] == "allow":  # ASTER_BRIDGE_EXEC=auto (design §4.6: allow-once at once, logged; never its text)
            if (await self._resolve_approval(approval_id, kind, "allow-once"))[0] == "ok":
                log.info("%s approval %s allowed once (ASTER_BRIDGE_EXEC=auto)", kind, one_line(approval_id)[:80])
        elif plan[0] == "deny":
            if (await self._resolve_approval(approval_id, kind, "deny"))[0] == "ok":  # only a deny that landed
                if plan[1]:
                    self._post(job.job_id, "notice", {"code": plan[1], "header": None, "aborted": None,
                                                      "cronPaused": None})
                if plan[2]:
                    self._log(job, plan[2])
        elif plan[0] == "decline":  # a send or post the phone cannot show whole: denied at once, the run told why
            if (await self._resolve_approval(approval_id, kind, "deny"))[0] == "ok":
                await self._tell_unshown(job, plan[1], approval_id, plan[2])
        elif job.pending is not None:
            job.waiting.append({"id": approval_id, "kind": kind, "fields": plan[1],
                                "expiresAtMs": approval.get("expiresAtMs"), "seenAt": self.clock()})
            self._dirty = True
        else:
            self._relay_approval(job, approval_id, kind, plan[1], approval.get("expiresAtMs"))

    def _approval_times(self, expires_ms, seen_at):
        """(OpenClaw's expiry, the fail-closed time) of an approval the bridge first saw at `seen_at` (None: now)."""
        seen = seen_at if _is_number(seen_at) else self.clock()
        expires_at = expires_ms / 1000 if _is_number(expires_ms) else seen + self.timing.default_expiry
        return expires_at, self._fail_closed_at(expires_at, seen), seen

    def _relay_approval(self, job, approval_id, kind, fields, expires_ms, seen_at=None):
        now = self.clock()
        expires_at, deadline, seen = self._approval_times(expires_ms, seen_at)
        if _due(now, deadline):  # already past its time: denied without asking (fail closed)
            self._to_deny.append((approval_id, kind))
            return
        ref = "c_" + secrets.token_hex(6)
        job.pending = PendingItem(ref=ref, kind="confirm", source=kind, record_id=approval_id, seen_at=seen,
                                  expires_at=expires_at, deadline=deadline)
        job.pause(now)
        self._dirty = True
        self._post(job.job_id, "confirm", dict({"ref": ref}, **fields, source=kind, expiresAt=wire_time(deadline)))

    # -- the cost guard ------------------------------------------------------------------------------------------------

    async def _poll_cost(self, job):
        try:
            row = await self._session_row(job)
        except GatewayError as exc:
            log.info("job %s: no session row (%s)", job.job_id, exc)
            return
        if row is None:
            return
        cost, tokens = row.get("estimatedCostUsd"), row.get("totalTokens")
        cap, token_cap = self.config.job_cost_cap_usd, self.config.job_token_cap
        if _is_number(cost) and cost >= cap:
            await self._stop_job(job, "failed", {"code": "budget", "text": f"Stopped at the {money(cap)} spending cap"})
        elif not _is_number(cost) and _is_number(tokens) and tokens >= token_cap:
            await self._stop_job(job, "failed", {"code": "budget", "text": f"Stopped at the {token_cap:,} token cap"})
        elif row.get("status") in LOST:
            await self._settle_row(job, row, subscribe=False)
        elif row.get("status") in DONE:
            await self._rescue_final(job)  # it ended, and its final never came: read it back

    async def _stop_job(self, job, kind, body):
        """End a run on the bridge's own rule (the cost guard, a deadline): abort it, then post why."""
        if not await self._abort(job):
            return
        self._end(job, kind, body)

    # -- deadlines (running time only: B11) ----------------------------------------------------------------------------

    async def _deadlines(self):
        now = self.clock()
        for job in list(self.jobs.values()):
            if job.closed or job.closing or not job.started or self._ending(job):  # a stop ends it: no wrap-up (B6)
                continue
            await self._expire_waiting(job, now)
            pending = job.pending
            if pending is not None:
                if pending.kind == "confirm" and pending.decision is None and _due(now, pending.deadline):
                    await self._end_pending(job, ("denied", "timeout"), None, deny_waiting=False)  # fail closed
                continue  # the clocks stand still while he is asked, and no wrap-up goes
            if job.repair_sent and _due(now, job.repair_deadline):
                await self._stop_job(job, "result", jobtext.unsure_result(job.label, job.final_text, _dt(now)))
                continue
            running, wrap, hard = job.running_seconds(now), job.limits["wrapSec"], job.limits["hardSec"]
            if running + EPSILON >= hard:
                await self._hard_stop(job, hard)
            elif running + EPSILON >= wrap and job.wrap_sent_for != wrap:
                try:
                    await self._call("chat.send", pk.chat_send_params(job.key, jobtext.WRAP_UP_MESSAGE,
                                                                      f"{job.job_id}:wrap:{wrap}", queue_mode="steer"))
                except GatewayRefused as exc:
                    log.info("wrap-up refused: %s", exc)
                except GatewayError:
                    continue  # sent on the next tick
                job.wrap_sent_for = wrap
                self._dirty = True

    async def _expire_waiting(self, job, now):
        """An approval still waiting behind the open item is denied at its own fail-closed time (B5), unseen."""
        for item in list(job.waiting):
            if not _is_number(item.get("seenAt")):
                item["seenAt"] = now  # a record from before seenAt was kept
                self._dirty = True
            if _due(now, self._approval_times(item.get("expiresAtMs"), item["seenAt"])[1]):
                if (await self._resolve_approval(item["id"], item["kind"], "deny"))[0] not in ("retry", "unknown"):
                    job.waiting.remove(item)
                    self._dirty = True

    async def _hard_stop(self, job, hard):
        """At hardSec: a final the bridge missed still wins; else abort, then an estimate from the found lines."""
        if await self._history_result(job):
            return
        found = list(self._pace[job.job_id].found)
        now = self.clock()
        if found:
            await self._stop_job(job, "result", found_result(found, job_label=job.label, stopped_at=hard, now=now))
        elif job.final_text:
            await self._stop_job(job, "result", jobtext.unsure_result(job.label, job.final_text, _dt(now)))
        else:
            await self._stop_job(job, "failed", {"code": "timeout",
                                                 "text": f"Nothing found within {duration_words(hard)}"})

    # -- stop everything and resume (design §4.7; B5, B6) --------------------------------------------------------------

    async def _run_control(self):
        while self._control:
            action, ends = self._control.pop(0)
            if action == "stop_all":
                await self._stop_jobs(ends)
                if self._connected():
                    await self._stop_gateway()
            else:
                await self._resume()
            self._dirty = True
        if self._connected() and _due(self.clock(), self._retry_at):
            if self._stop_keys or self._stop_labels or self._halt_due is not None:  # what needed the gateway
                await self._stop_gateway()
            if not self.halted and self.state.halt_paused_cron:  # what a resume could not re-enable
                await self._resume_cron()

    async def _stop_jobs(self, ends):
        """The jobs a stop ends: every open Aster item first (a confirm answered no before any run stops, B5), then
        cancelled stop_all per job and the job closed. A started job's session goes to the stop's keys, aborted by
        _stop_gateway; when its own no could not land, or the gateway is down (the run goes on until its abort lands,
        and may ask something new meanwhile), its open items are closed by session then, still before the abort. A
        job whose create's answer never came goes to the stop's labels (_keep_unbound): the sweep of every active run
        would catch its run, but not after a resume that comes before the gateway is back."""
        for job in [job for job in list(self.jobs.values()) if job.job_id in ends]:
            if job.started:
                items_done = await self._end_pending(job, ("denied", "timeout"), ("cancelled", "timeout"))
                self._stop_keys[job.key] = {"runIds": list(job.run_ids[-20:]),
                                            "items": not (items_done and self._connected())}
            else:
                self._keep_unbound(job)
            self._post(job.job_id, "cancelled", {"by": "stop_all"})
            self._close(job)
        self._save()

    async def _stop_gateway(self):
        """The gateway part of stop everything, tried again after a reconnect or every 30 s until all of it landed.

        0. Each kept label looked up (a job forgotten while its create's answer had not come): a session with it is a
           stopped Aster session from then on.
        1. The open items of stopped Aster sessions whose own no did not land: a single confirm answered no, other
           questions cancelled, approvals denied (B5: before their runs stop).
        2. Every stopped Aster session aborted, whether or not a resume came since (the stop ended those jobs).
        3. While the stop is still due (no resume since): every other running or queued session on the gateway aborted
           (his own too), every other pending question answered no (a confirm) or cancelled and approval denied,
           enabled cron jobs paused when admin.
        One notice halted, with the counts of every attempt, once all of that landed (WIRE.md section 9). A resume
        that comes first makes the notice moot: none is posted, and only steps 0 to 2 go on (_stop_kept).
        """
        halting = self._halt_due is not None
        counts = dict(self._halt_due) if halting else {"aborted": 0, "cronPaused": 0}
        complete, aborted, tried = await self._stop_kept()
        counts["aborted"] += aborted
        if halting:
            keys = []
            try:
                reply = await self._call("sessions.list", pk.sessions_list_params(
                    active_minutes=STOP_ACTIVE_MINUTES, limit=STOP_LIMIT))
                keys = [row["key"] for row in items_in(reply, "sessions", "rows", "items")
                        if row.get("status") in ACTIVE and isinstance(row.get("key"), str) and row["key"] not in tried]
            except GatewayRefused as exc:
                log.warning("stop everything: session list refused (%s); aborting Aster's runs only", exc)
            except GatewayError as exc:
                log.warning("stop everything: no session list (%s)", exc)
                complete = False
            for key in dict.fromkeys(keys):  # every other active run: his chats and cron runs too
                outcome, landed = await self._abort_key(key)
                if outcome in ("retry", "unknown"):
                    complete = False
                    continue
                counts["aborted"] += 1 if landed else 0
            complete = await self._sweep_items() and complete
            paused, cron_complete = await self._pause_cron()
            counts["cronPaused"] += paused
            complete = complete and cron_complete
            if complete:
                self._post(None, "notice", {"code": "halted", "header": None, "aborted": counts["aborted"],
                                            "cronPaused": counts["cronPaused"]})
                self._halt_due = None
            else:
                self._halt_due = counts
        if not complete:
            self._retry_at = self.clock() + RETRY_SEC
        self._save()

    async def _stop_kept(self):
        """Steps 0 to 2 of _stop_gateway, also a revoke's: the kept labels looked up, the open items of kept sessions
        whose own no did not land closed, then every kept session aborted (kept, its items to close first next time,
        while its abort does not land). (complete, runs aborted, the keys tried)."""
        complete = await self._find_kept_labels()
        needs = {key for key, info in self._stop_keys.items() if info.get("items")}
        if needs:
            if await self._close_items(needs):
                for key in needs:
                    self._stop_keys[key]["items"] = False
            else:
                complete = False
        tried, aborted = list(self._stop_keys), 0
        for key in tried:
            outcome, landed = await self._abort_key(key)
            if outcome in ("retry", "unknown"):
                complete = False
                self._stop_keys[key]["items"] = True  # the run went on, and may ask again: its items first next time
                continue
            aborted += 1 if landed else 0
            self._stop_keys.pop(key, None)
        return complete, aborted, tried

    async def _find_kept_labels(self):
        """Each kept label looked up (_session_by_label): the session with it becomes a kept session (its open items
        still to answer no, then its run to abort); when OpenClaw shows none, the create never landed and nothing is
        left to stop. False while a label could not be looked up: it stays kept."""
        complete = True
        for label in list(self._stop_labels):
            known, row = await self._session_by_label(label)
            if not known:
                complete = False
                continue
            if row is not None:
                info = self._stop_keys.setdefault(row["key"], {"runIds": [], "items": True})
                run = row.get("lastRunId")
                if isinstance(run, str) and run and run not in info["runIds"]:
                    info["runIds"] = (info["runIds"] + [run])[-20:]
                info["items"] = True
            self._stop_labels.remove(label)
            self._dirty = True
        return complete

    async def _session_by_label(self, label):
        """(True, row) for the session OpenClaw shows with this label, (True, None) when it shows none, (False, None)
        when that is not known (no answer). sessions.list by label, then the active sessions (a lookup refused, or
        showing none, is looked for there too), matched by the exact label as a start adopts its session."""
        answered = False
        for params in (pk.sessions_list_params(label=label),
                       pk.sessions_list_params(active_minutes=STOP_ACTIVE_MINUTES, limit=STOP_LIMIT)):
            try:
                reply = await self._call("sessions.list", params)
            except GatewayRefused as exc:
                log.info("stop: a session lookup was refused (%s)", exc)
                continue
            except GatewayError as exc:
                log.info("stop: no session lookup yet (%s)", exc)
                return False, None
            answered = True
            row = next((item for item in items_in(reply, "sessions", "rows", "items")
                        if item.get("label") == label and isinstance(item.get("key"), str) and item["key"]), None)
            if row is not None:
                return True, row
        return answered, None

    async def _abort_key(self, key):
        """sessions.abort for one session: (outcome as _resolve, True when a run was aborted)."""
        if not self._connected():
            return "retry", False
        try:
            reply = await self._call("sessions.abort", pk.sessions_abort_params(key))
        except GatewayRefused as exc:
            return refusal_kind(exc), False
        except GatewayError:
            return "unknown", False
        return "ok", isinstance(reply, dict) and bool(reply.get("abortedRunId"))

    async def _close_items(self, keys):
        """Every pending question and approval of these stopped Aster sessions: a single confirm answered with its
        no, other questions cancelled, approvals denied. False when a list could not be read or a resolve did not
        land."""
        runs = {run for key in keys for run in self._stop_keys.get(key, {}).get("runIds", [])}

        def stopped(item):  # by session (sessionKey, sourceSessionKey, request.sessionKey), else by run
            return item_session(item) in keys or item_run(item) in runs

        complete = True
        try:
            records = records_in(await self._call("question.list", pk.question_list_params())) or []
        except GatewayRefused as exc:
            log.warning("stop everything: question.list refused (%s)", exc)
            records = []
        except GatewayError:
            records, complete = [], False
        for record in records:
            if record.get("status") in (None, "pending") and stopped(record):
                questions = [item for item in record["questions"] if isinstance(item, dict)][:3]
                complete = await self._fail_record(record, questions) and complete
        for method, kind in (("exec.approval.list", "exec"), ("plugin.approval.list", "plugin")):
            try:
                items = items_in(await self._call(method, {}), "approvals", "items", "requests")
            except GatewayRefused as exc:
                log.warning("stop everything: %s refused (%s)", method, exc)
                continue
            except GatewayError:
                complete = False
                continue
            for item in items:
                if isinstance(item.get("id"), str) and item.get("status") in (None, "pending") and stopped(item):
                    presentation = item.get("presentation") if isinstance(item.get("presentation"), dict) else {}
                    item_kind = presentation.get("kind") if presentation.get("kind") in APPROVAL_KINDS else kind
                    if (await self._resolve_approval(item["id"], item_kind, "deny"))[0] in ("retry", "unknown"):
                        complete = False
        return complete

    async def _pause_cron(self):
        """With admin: every enabled cron job paused, its id kept for the resume. (paused now, complete).

        cron.list pages (at most 200 a page): every page of enabled jobs is read before any is paused, since pausing
        one moves the rest up an enabled-only list. A page that fails to come still lets the pages read so far be
        paused (stop everything goes as far as it can), and the stop is tried again later."""
        if not self._hello("cron_pause"):
            return 0, True
        crons, complete = [], True
        for page in range(CRON_PAGES_MAX):
            try:
                rows = items_in(await self._call("cron.list", pk.cron_list_params(offset=page * pk.CRON_PAGE)),
                                "jobs", "crons", "items")
            except GatewayRefused as exc:  # an answer: nothing more this bridge may pause
                log.warning("stop everything: cron.list refused (%s)", exc)
                break
            except GatewayError as exc:
                log.warning("stop everything: cron not all paused (%s)", exc)
                complete = False
                break
            crons += rows
            if len(rows) < pk.CRON_PAGE:
                break
        paused = 0
        for cron in crons:
            cron_id = cron.get("id")
            if cron.get("enabled") is not True or not isinstance(cron_id, str):
                continue
            try:
                await self._call("cron.update", pk.cron_update_params(cron_id, enabled=False))
            except GatewayRefused as exc:
                log.warning("stop everything: a cron job was not paused (%s)", exc)
                continue
            except GatewayError:
                return paused, False
            if cron_id not in self.state.halt_paused_cron:
                self.state.halt_paused_cron.append(cron_id)
            paused += 1
        return paused, complete

    async def _sweep_items(self):
        """Every pending question on the gateway answered no when it is a confirm (B5: a cancelled one lets a run whose
        abort did not land go on with its best judgment), else cancelled; every pending approval denied. False if one
        failed."""
        complete = True
        try:
            for record in records_in(await self._call("question.list", pk.question_list_params())) or []:
                if record.get("status") in (None, "pending") and record["id"] not in self._handled:
                    questions = [item for item in record["questions"] if isinstance(item, dict)][:3]
                    if not await self._fail_record(record, questions):
                        complete = False
        except GatewayRefused as exc:
            log.warning("stop everything: question.list refused (%s)", exc)
        except GatewayError as exc:
            log.warning("stop everything: questions not swept (%s)", exc)
            complete = False
        for method, kind in (("exec.approval.list", "exec"), ("plugin.approval.list", "plugin")):
            try:
                items = items_in(await self._call(method, {}), "approvals", "items", "requests")
            except GatewayRefused as exc:
                log.warning("stop everything: %s refused (%s)", method, exc)
                continue
            except GatewayError as exc:
                log.warning("stop everything: %s failed (%s)", method, exc)
                complete = False
                continue
            for item in items:
                if isinstance(item.get("id"), str) and item.get("status") in (None, "pending") \
                        and item["id"] not in self._handled:
                    presentation = item.get("presentation") if isinstance(item.get("presentation"), dict) else {}
                    item_kind = presentation.get("kind") if presentation.get("kind") in APPROVAL_KINDS else kind
                    if (await self._resolve_approval(item["id"], item_kind, "deny"))[0] in ("retry", "unknown"):
                        complete = False
        return complete

    async def _resume(self):
        self._halt_due = None  # a stop not yet complete is moot now: no halted notice will follow the resume
        await self._resume_cron()
        self._post(None, "notice", {"code": "resumed", "header": None, "aborted": None, "cronPaused": None})
        self._save()

    async def _resume_cron(self):
        for cron_id in list(self.state.halt_paused_cron):
            try:
                await self._call("cron.update", pk.cron_update_params(cron_id, enabled=True))
            except GatewayRefused as exc:
                log.info("cron job not re-enabled (%s): forgotten", exc)
            except GatewayError:
                self._retry_at = self.clock() + RETRY_SEC
                return
            self.state.halt_paused_cron.remove(cron_id)
            self._dirty = True
