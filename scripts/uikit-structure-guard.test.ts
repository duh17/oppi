import { describe, expect, test } from "bun:test";
import { chatBuild } from "./uikit-structure-guard";

describe("a chat built outside its lock's screen", () => {
  test.each([
    "let chat = ChatViewController(sessionId: id)",
    "let chat = ChatViewController.init(sessionId: id)",
    "let chat: ChatViewController = .init(sessionId: id)",
    "var chat: ChatViewController? = .init(sessionId: id)",
    "ids.map(ChatViewController.init)",
  ])("is seen in %s", (line) => {
    expect(line.match(chatBuild)).toHaveLength(1);
  });

  test.each([
    "final class ChatViewController: UIViewController {",
    "private(set) var chat: ChatViewController?",
    "let route: ChatRouteViewController = .init(target: target)",
    "SettingsChatViewController(root: root)",
    "screen as? ChatViewController",
  ])("is not seen in %s", (line) => {
    expect(line.match(chatBuild)).toBeNull();
  });
});
