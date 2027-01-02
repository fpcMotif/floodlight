import { mount } from "nsh";
import { Window } from "nsh/desktop";
import { Panel } from "./src/Panel";

mount(() => (
  <Window
    id="main"
    kind="popup"
    title="Nanospot"
    defaultSize={{ width: 680, height: 500 }}
    defaultPosition="center"
    closeOnBlur={false}
    closeOnEscape={false}
  >
    {Panel}
  </Window>
));
