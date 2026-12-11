use super::*;
use agent_core::ports::{BranchPullRequest, PullRequestState};

const AUTH_PR: &str = "https://github.com/acme/api/pull/69181";

fn fleet() -> Model {
    crate::fixtures::on_branches()
}

fn open(number: u64, branch: &str, cross_repository: bool, title: &str) -> BranchPullRequest {
    crate::fixtures::open_pull_request(number, branch, cross_repository, title)
}

fn listed(m: &mut Model, repo: &str, result: Result<Vec<BranchPullRequest>, Unavailable>) {
    update(
        m,
        Msg::PullRequests {
            repo: root(repo),
            result,
        },
    );
}

/// Every repo asked for, `api` answering with its open pull requests and
/// `web` with none.
fn indexed() -> Model {
    let mut m = fleet();
    assert_eq!(asked(&tick_now(&mut m)).len(), 2);
    listed(
        &mut m,
        "/src/api",
        Ok(vec![
            open(69181, "fix-login", false, "Refresh tokens on 401"),
            open(7, "main", true, "Docs from a fork"),
        ]),
    );
    listed(&mut m, "/src/web", Ok(Vec::new()));
    m
}

fn asked(effects: &[Effect]) -> Vec<String> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::ListPullRequests(ask) => Some(ask.repo.path().display().to_string()),
            _ => None,
        })
        .collect()
}

fn asked_branches(effects: &[Effect]) -> Vec<(String, Vec<String>)> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::ListPullRequests(ask) => Some((
                ask.repo.path().display().to_string(),
                ask.branches.iter().map(ToString::to_string).collect(),
            )),
            _ => None,
        })
        .collect()
}

fn auth_switched_to(m: &mut Model, branch: &str) {
    update(
        m,
        Msg::Snapshot(Ok((
            crate::fixtures::branches_with_auth_on(branch),
            Vec::new(),
        ))),
    );
}
fn lookups(effects: &[Effect]) -> Vec<(u64, Ticket)> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::LookUpBranch { pr, ticket } => Some((pr.number, *ticket)),
            _ => None,
        })
        .collect()
}

fn tick_now(m: &mut Model) -> Vec<Effect> {
    let now = m.clock;
    tick_at(m, now)
}

fn tick_after(m: &mut Model, after: Duration) -> Vec<Effect> {
    let at = Moment {
        wall: m.clock.wall + after,
        mono: m.clock.mono + after,
    };
    tick_at(m, at)
}

fn names(m: &Model, query: &str) -> Vec<String> {
    switcher_names(m, query)
        .iter()
        .map(ToString::to_string)
        .collect()
}

fn switcher_rows(m: &Model) -> Vec<SwitchRow> {
    match &m.overlay {
        Overlay::Switcher(switcher) => switcher::rows(m, switcher),
        _ => panic!("the switcher is open"),
    }
}

fn unreachable(text: &str) -> Unavailable {
    Unavailable {
        kind: Unlisted::Unreachable,
        cause: Cause::message(text.into()),
    }
}

fn status(m: &Model) -> Option<String> {
    m.status.as_ref().map(|s| s.text.clone())
}

fn mins(n: u64) -> Duration {
    Duration::from_secs(n * 60)
}

#[test]
fn agents_are_found_by_their_branch() {
    let m = fleet();
    assert_eq!(names(&m, "invoices"), ["billing"]);
}

#[test]
fn agents_are_found_by_their_pull_requests_number_with_or_without_a_hash() {
    let m = indexed();
    assert_eq!(names(&m, "69181"), ["auth"]);
    assert_eq!(names(&m, "#69181"), ["auth"]);
    assert_eq!(names(&m, "#7"), ["review"], "a fork's is reviewed on pr/7");
}

#[test]
fn agents_are_found_by_their_pull_requests_title() {
    let m = indexed();
    assert_eq!(names(&m, "tokens on"), ["auth"]);
}

#[test]
fn a_name_match_outranks_a_branch_match_listed_before_it() {
    let m = fleet();
    assert_eq!(
        names(&m, "login"),
        ["login", "auth"],
        "auth sorts first by name but only its branch matches"
    );
}

#[test]
fn a_pasted_pull_request_link_selects_the_agent_on_its_branch_from_the_index() {
    let mut m = indexed();
    update(&mut m, key(KeyCode::Char(' ')));
    update(&mut m, Msg::Paste(AUTH_PR.into()));
    assert_eq!(
        lookups(&tick_now(&mut m)),
        [],
        "the index knows it, so nothing is looked up"
    );
    assert_eq!(
        switcher_rows(&m),
        [SwitchRow::Agent {
            name: name("auth"),
            field: switcher::SearchField::Url,
        }],
        "web's login is on a fix-login of another repo"
    );
    update(&mut m, key(KeyCode::Enter));
    assert!(matches!(m.overlay, Overlay::None));
    assert_eq!(selected(&m).as_deref(), Some("auth"));
}

#[test]
fn a_pull_request_the_index_lacks_is_looked_up_and_its_agent_selected() {
    let mut m = indexed();
    update(&mut m, key(KeyCode::Char(' ')));
    type_text(&mut m, "https://github.com/ACME/api/pull/900");
    let looked = lookups(&tick_now(&mut m));
    let [(900, ticket)] = looked.as_slice() else {
        panic!("one lookup of #900: {looked:?}");
    };
    assert!(matches!(
        switcher_rows(&m).as_slice(),
        [SwitchRow::Finding(pr)] if pr.number == 900
    ));
    assert_eq!(lookups(&tick_now(&mut m)), [], "asked once while it waits");
    update(
        &mut m,
        Msg::PullRequestBranch {
            ticket: *ticket,
            result: Ok(own_head("chore/invoices")),
        },
    );
    update(&mut m, key(KeyCode::Enter));
    assert_eq!(selected(&m).as_deref(), Some("billing"));
}

#[test]
fn a_looked_up_branch_prefers_the_agent_in_the_repo_the_index_says_hosts_it() {
    let mut m = indexed();
    update(&mut m, key(KeyCode::Char(' ')));
    type_text(&mut m, "https://github.com/acme/api/pull/901");
    let [(_, ticket)] = lookups(&tick_now(&mut m))[..] else {
        panic!("one lookup");
    };
    update(
        &mut m,
        Msg::PullRequestBranch {
            ticket,
            result: Ok(own_head("fix-login")),
        },
    );
    assert_eq!(
        switcher_rows(&m),
        [SwitchRow::Agent {
            name: name("auth"),
            field: switcher::SearchField::Url,
        }]
    );
}

#[test]
fn a_pull_request_no_agent_is_on_offers_to_check_it_out_in_the_form() {
    let mut m = indexed();
    update(&mut m, key(KeyCode::Char(' ')));
    type_text(&mut m, "https://github.com/acme/api/pull/902");
    let [(_, ticket)] = lookups(&tick_now(&mut m))[..] else {
        panic!("one lookup");
    };
    update(
        &mut m,
        Msg::PullRequestBranch {
            ticket,
            result: Ok(own_head("nobody/has-this")),
        },
    );
    assert!(matches!(
        switcher_rows(&m).as_slice(),
        [SwitchRow::Checkout(pr)] if pr.number == 902
    ));
    update(&mut m, key(KeyCode::Enter));
    let Overlay::New(form) = &m.overlay else {
        panic!("the checkout form opens");
    };
    assert_eq!(form.kind, FormKind::Checkout);
    assert_eq!(form.task, "https://github.com/acme/api/pull/902");
}

#[test]
fn a_failed_lookup_still_offers_the_checkout() {
    let mut m = fleet();
    update(&mut m, key(KeyCode::Char(' ')));
    type_text(&mut m, "https://github.com/acme/api/pull/903");
    let [(_, ticket)] = lookups(&tick_now(&mut m))[..] else {
        panic!("one lookup");
    };
    update(
        &mut m,
        Msg::PullRequestBranch {
            ticket,
            result: Err(Cause::message("offline".into())),
        },
    );
    assert!(matches!(
        switcher_rows(&m).as_slice(),
        [SwitchRow::Checkout(pr)] if pr.number == 903
    ));
}

#[test]
fn a_failed_listing_leaves_search_on_local_fields_and_says_so_once_per_kind() {
    let mut m = fleet();
    assert_eq!(asked(&tick_now(&mut m)).len(), 2);
    listed(&mut m, "/src/api", Err(unreachable("error connecting")));
    assert!(
        status(&m).is_some_and(|s| s.contains("error connecting")),
        "{:?}",
        status(&m)
    );
    m.status = None;
    listed(&mut m, "/src/web", Err(unreachable("error connecting")));
    assert_eq!(status(&m), None, "the same kind isn't said again");
    assert_eq!(names(&m, "invoices"), ["billing"]);
    assert_eq!(names(&m, "69181"), Vec::<String>::new());
}

#[test]
fn a_repo_not_on_the_forge_says_nothing() {
    let mut m = fleet();
    tick_now(&mut m);
    listed(
        &mut m,
        "/src/api",
        Err(Unavailable {
            kind: Unlisted::NotHosted,
            cause: Cause::message("no git remotes found".into()),
        }),
    );
    assert_eq!(status(&m), None);
}

#[test]
fn pull_requests_are_listed_at_a_slow_cadence_and_again_when_the_switcher_opens_on_stale_ones() {
    let mut m = indexed();
    assert_eq!(asked(&tick_after(&mut m, mins(1))), Vec::<String>::new());
    assert_eq!(
        asked(&update(&mut m, key(KeyCode::Char(' ')))),
        Vec::<String>::new(),
        "a minute old is fresh enough to open on"
    );
    update(&mut m, key(KeyCode::Esc));

    tick_after(&mut m, mins(2));
    assert_eq!(
        asked(&update(&mut m, key(KeyCode::Char(' ')))),
        ["/src/api", "/src/web"],
        "three minutes old is stale to open on"
    );
    assert_eq!(
        asked(&update(&mut m, key(KeyCode::Esc))),
        Vec::<String>::new()
    );
    assert_eq!(
        asked(&update(&mut m, key(KeyCode::Char(' ')))),
        Vec::<String>::new(),
        "not asked again while asking"
    );
    assert_eq!(names(&m, "#69181"), ["auth"], "kept while asking");
    listed(&mut m, "/src/api", Ok(Vec::new()));
    listed(&mut m, "/src/web", Ok(Vec::new()));
    update(&mut m, key(KeyCode::Esc));

    assert_eq!(asked(&tick_after(&mut m, mins(4))), Vec::<String>::new());
    assert_eq!(
        asked(&tick_after(&mut m, mins(1))),
        ["/src/api", "/src/web"],
        "five minutes after the last answer"
    );
}

#[test]
fn a_late_answer_for_a_repo_not_being_asked_about_is_dropped() {
    let mut m = indexed();
    listed(
        &mut m,
        "/src/web",
        Ok(vec![open(1, "fix-login", false, "stray")]),
    );
    assert_eq!(names(&m, "stray"), Vec::<String>::new());
}

#[test]
fn each_repo_is_asked_about_the_branches_its_agents_are_on_and_no_detached_head() {
    let mut m = fleet();
    assert_eq!(
        asked_branches(&tick_now(&mut m)),
        [
            (
                "/src/api".to_string(),
                vec![
                    "chore/invoices".to_string(),
                    "fix-login".to_string(),
                    "pr/7".to_string()
                ]
            ),
            ("/src/web".to_string(), vec!["fix-login".to_string()]),
        ]
    );
}

#[test]
fn a_merged_pull_request_is_found_and_its_link_selects_the_agent() {
    let mut m = fleet();
    tick_now(&mut m);
    listed(
        &mut m,
        "/src/api",
        Ok(vec![crate::fixtures::pull_request(
            69181,
            "fix-login",
            false,
            PullRequestState::Merged,
            "Refresh tokens on 401",
        )]),
    );
    assert_eq!(names(&m, "#69181"), ["auth"]);
    update(&mut m, key(KeyCode::Char(' ')));
    update(&mut m, Msg::Paste(AUTH_PR.into()));
    assert_eq!(lookups(&tick_now(&mut m)), [], "the index knows it");
    update(&mut m, key(KeyCode::Enter));
    assert_eq!(selected(&m).as_deref(), Some("auth"));
}

#[test]
fn a_repo_is_asked_again_when_its_agents_branches_change_but_not_while_asking() {
    let mut m = fleet();
    tick_now(&mut m);
    auth_switched_to(&mut m, "fix-logout");
    assert_eq!(
        asked(&tick_now(&mut m)),
        Vec::<String>::new(),
        "not asked again while asking"
    );
    listed(&mut m, "/src/api", Ok(Vec::new()));
    listed(&mut m, "/src/web", Ok(Vec::new()));
    assert_eq!(
        asked_branches(&tick_now(&mut m)),
        [(
            "/src/api".to_string(),
            vec![
                "chore/invoices".to_string(),
                "fix-logout".to_string(),
                "pr/7".to_string()
            ]
        )],
        "the answer was about fix-login, so only api is asked again"
    );
    listed(
        &mut m,
        "/src/api",
        Ok(vec![open(69200, "fix-logout", false, "Log out")]),
    );
    assert_eq!(names(&m, "#69200"), ["auth"]);
    assert_eq!(asked(&tick_now(&mut m)), Vec::<String>::new());
}
