use super::*;
use pretty_assertions::assert_eq;

fn shell_with_focus(route: DashboardRoute, focused: DashboardRoute) -> ShellState {
    let mut shell = ShellState::snapshot_fixture();
    shell.dashboard_route = route;
    shell.session_list.focused = focused == DashboardRoute::Sessions;
    shell.settings.focused = focused == DashboardRoute::Settings;
    shell.agents_focused = focused == DashboardRoute::Agents;
    shell
}

#[test]
fn a_pane_owns_the_keyboard_only_while_its_own_route_is_visible() {
    for route in DashboardRoute::ALL {
        for focused in DashboardRoute::ALL {
            let mut shell = shell_with_focus(route, focused);
            let pane = (route == focused && route != DashboardRoute::Status).then_some(route);
            assert_eq!(shell.focused_dashboard_pane(), pane);

            shell.dashboard_visible = false;
            assert_eq!(shell.focused_dashboard_pane(), None);
        }
    }
}

#[test]
fn focusing_a_route_scrolls_its_pane_to_the_top_and_skips_status() {
    for route in DashboardRoute::ALL {
        let mut shell = shell_with_focus(route, DashboardRoute::Status);
        shell.dashboard_scroll.set(5);
        shell.focus_dashboard_pane();
        let expected = match route {
            DashboardRoute::Status => (None, 5),
            DashboardRoute::Sessions | DashboardRoute::Agents | DashboardRoute::Settings => {
                (Some(route), 0)
            }
        };
        assert_eq!(
            (shell.focused_dashboard_pane(), shell.dashboard_scroll.get()),
            expected
        );
    }
}
