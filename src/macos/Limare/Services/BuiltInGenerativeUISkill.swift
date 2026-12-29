import Foundation

enum BuiltInGenerativeUISkill {
    static let skillID = "generative-ui"
    static let version = "1.4.0"

    static func targetDirectoryURL(fileManager: FileManager = .default) -> URL {
        SkillScanner.builtInSkillsRoot(fileManager: fileManager)
            .appendingPathComponent(skillID, isDirectory: true)
    }

    /// Idempotently syncs the built-in `generative-ui` skill to Application Support
    /// only when missing or outdated. Callers using custom test roots should skip this.
    static func syncIfNeeded(fileManager: FileManager = .default) {
        SkillScanner.syncBuiltInSkill(
            id: skillID,
            version: version,
            markdownContent: markdownContent,
            fileManager: fileManager
        )
    }

    static let markdownContent: String = #"""
---
name: generative-ui
description: Render native interactive UI cards, metrics, lists, and real-data charts inline in Limare chat messages using ```spec JSON patches. Read this skill whenever the user asks for generative UI or interactive components, or when a visual card or chart materially helps.
version: \#(version)
hidden: true
---

# Limare Generative UI (`spec` Fence)

Answer normally in natural language. Use `spec` blocks for visual presentation and local interaction, such as charts, dashboards, comparisons, and local filtering. Explain key conclusions in text before UI. Charts require real data actually supplied or retrieved; explain gaps and never invent data. Local UI state is not sent back to the agent. When the user's answer is needed to continue the task, use `ask_user_question` when available.

## Output Format

Put UI in a top-level ` ```spec ` fence containing RFC 6902 JSON patches, one JSON object per line:
1. Set `/root` first. **`/root` MUST be a string element key (e.g. `"main"`), NEVER an element object.** If `/root` is an object or missing from `/elements`, the block fails to render and falls back to raw code.
2. Define `/elements/<key>` for the root key and every referenced child key. Each element value has `type`, `props`, and `children` (and optional `visible`, `repeat`, `on`).
3. Initialize any referenced state under `/state/<name>`.
4. Keep prose outside the ` ```spec ` fence. If you show an example ` ```spec ` block as documentation, wrap it in a longer outer fence (e.g. four backticks ````text).

## Allowed Components & Props

Do **not** use `Image`, `Input`, forms, toast, navigation, or any unlisted component:

- `Stack(direction: vertical|horizontal, gap, align, justify)`
- `Grid(columns, gap)`
- `Card(title, description, icon, tint)`
- `Heading(text, level: h1|h2|h3|h4)`
- `Text(text, variant: body|lead|caption|muted|code)`
- `Metric(label, value, detail, trend: up|down|neutral, icon, tint)`
- `Badge(text, variant: default|secondary|success|warning|destructive|outline)`
- `Alert(title, message, type: info|success|warning|error)`
- `List(title)`
- `ListItem(title, subtitle, icon, tint, trailing)`
- `Progress(value, max, label, tint)`
- `Separator`
- `Button(label, variant: primary|secondary|danger, icon, disabled)`
- `Switch(label, description, checked)`
- `BarChart(title, data, xKey, yKey, tint, height)`
- `LineChart(title, data, xKey, yKey, tint, height)`

## Strict Value & State Rules

- `children` is an array of element key strings (`["a","b"]`), never inline objects.
- `ListItem` `children` are trailing accessories (e.g. a `Switch` or `Button`), not a nested list.
- Numeric props: `Grid.columns`, `Progress.value`, `Progress.max`, chart `height`.
- Boolean props: `Switch.checked`, `Button.disabled`.
- Chart `data`: array of objects (`[{...}]`), with `xKey` naming the category field and `yKey` naming the numeric field.
- `icon`: valid macOS SF Symbol name (e.g. `chart.bar.fill`); omit if unsure.
- `tint`: `blue | green | orange | red | purple | pink | teal | indigo | yellow | brown | gray | mint | cyan`.
- `gap`: `none | xs | sm | md | lg | xl` or a number.
- State & expressions: `$state`, `$bindState`, `$bindItem`, `$item`, `$index`, `$cond`, `$template`, `repeat`, `visible`. Use JSON Pointer paths such as `/show` or `/items`.
- `Button` and `Switch` may use `on.press` / `on.change` with `setState`, `pushState`, or `removeState` for **local display state only**. Do not use `watch`, custom actions, `confirm`, `onSuccess`, `onError`, or invoke tools via UI.
- Use `$item` and `$index` only inside a `repeat` subtree; `$bindItem` binds a field of the current repeated row.
- In `pushState`, use `"id": "$id"` when pushing into a keyed `repeat` array so repeated clicks do not collide on duplicate keys.
- `Progress` displays the computed percentage automatically on the right; do not repeat a manual percentage inside `label`.
- Use `Metric.trend` (`up`/`down`) only for real deltas or rates of change, never for static dates or total capacities.
- When a `ListItem` has a trailing `Switch`, avoid static checkmark icons that contradict the toggle state, and make the toggle meaning clear in `title`/`subtitle` (trailing switches hide their own text label).
- Controls that act on a conditional `List` should share the same `visible` condition.
- `$template` syntax: `{"$template": "Total: ${/total}"}`.

## Valid Format Examples

These are format examples, not facts about the user's task.

### Example 1: Card + Metric + BarChart with `$state`

````text
```spec
{"op":"add","path":"/root","value":"card"}
{"op":"add","path":"/elements/card","value":{"type":"Card","props":{"title":"开支","icon":"chart.bar.fill","tint":"indigo"},"children":["note","chart"]}}
{"op":"add","path":"/elements/note","value":{"type":"Text","props":{"text":"月度变化","variant":"muted"},"children":[]}}
{"op":"add","path":"/elements/chart","value":{"type":"BarChart","props":{"data":{"$state":"/rows"},"xKey":"month","yKey":"amount","tint":"indigo","height":180},"children":[]}}
{"op":"add","path":"/state/rows","value":[{"month":"1月","amount":1200},{"month":"2月","amount":2000}]}
```
````

### Example 2: Local interaction (`$bindState`, `visible`, `repeat`, `$cond`, `removeState`, `setState`)

````text
```spec
{"op":"add","path":"/root","value":"main"}
{"op":"add","path":"/elements/main","value":{"type":"Stack","props":{"direction":"vertical","gap":"md"},"children":["toggle","list","actions","note"]}}
{"op":"add","path":"/elements/toggle","value":{"type":"Switch","props":{"label":"显示检查项","checked":{"$bindState":"/show"}},"children":[]}}
{"op":"add","path":"/elements/list","value":{"type":"List","props":{"title":"本地清单（右侧开关可切换状态）"},"visible":{"$state":"/show","eq":true},"repeat":{"statePath":"/items","key":"id"},"children":["row"]}}
{"op":"add","path":"/elements/row","value":{"type":"ListItem","props":{"title":{"$item":"title"},"subtitle":{"$item":"note"}},"children":["item-switch","remove"]}}
{"op":"add","path":"/elements/item-switch","value":{"type":"Switch","props":{"label":"完成","checked":{"$bindItem":"done"}},"children":[]}}
{"op":"add","path":"/elements/remove","value":{"type":"Button","props":{"label":"移除","variant":"secondary"},"on":{"press":{"action":"removeState","params":{"statePath":"/items","index":{"$index":true}}}},"children":[]}}
{"op":"add","path":"/elements/actions","value":{"type":"Stack","props":{"direction":"horizontal","gap":"sm"},"visible":{"$state":"/show","eq":true},"children":["hide"]}}
{"op":"add","path":"/elements/hide","value":{"type":"Button","props":{"label":"收起清单","variant":"secondary"},"on":{"press":{"action":"setState","params":{"statePath":"/show","value":false}}},"children":[]}}
{"op":"add","path":"/elements/note","value":{"type":"Text","props":{"text":{"$cond":{"$state":"/show","eq":true},"$then":"当前仅在卡片本地切换与筛选状态。","$else":"清单已收起，打开上方开关可重新展开。"}},"children":[]}}
{"op":"add","path":"/state/show","value":true}
{"op":"add","path":"/state/items","value":[{"id":"lint","title":"静态检查","note":"核对编译警告与格式","done":true},{"id":"tests","title":"单元测试","note":"核对核心回归用例","done":false}]}
```
````
"""#
}
