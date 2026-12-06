defmodule DomainContract.ComponentContractTest do
  use ExUnit.Case, async: false

  test "a component requires a single contract, model and renderer" do
    for adapter <- [DomainContract.Component.Html, DomainContract.Component.Live] do
      assert {:contract, 1} in adapter.__info__(:macros)
      refute {:contract, 2} in adapter.__info__(:macros)
    end

    contract = "contract do\nmodel do end\nrender &template/1\nend"

    for {body, message} <- [
          {"", "declare contract do"},
          {contract <> "\n" <> contract, "declare contract once"},
          {"contract do\nmodel do end\nend", "declare exactly one render"},
          {"contract do\nrender &template/1\nend", "declare exactly one model"},
          {"contract do\nmodel do end\nrender &missing/1\nend", "expected defp missing/1"}
        ] do
      assert_raise CompileError, ~r/#{Regex.escape(message)}/, fn ->
        Code.compile_string("""
        defmodule Fixture.Incomplete do
          use DomainContract.Component.Html
          #{body}
          defp template(assigns), do: ~H|<p />|
        end
        """)
      end
    end
  end

  @tag :tmp_dir
  test "the compiler closes callback and implementation bypasses on an incremental build", %{
    tmp_dir: dir
  } do
    on_exit(fn -> File.rm_rf!(dir) end)
    project(dir, [])

    File.write!(Path.join(dir, "lib/draft.ex"), """
    defmodule Fixture.Draft do
      def edit(%{"text" => text}, socket), do: Phoenix.Component.assign(socket, :text, text)
      def label, do: "Draft"
      def address(id), do: "editor-" <> id
    end
    """)

    component = fn declarations, extra ->
      File.write!(Path.join(dir, "lib/editor.ex"), """
      defmodule Fixture.Editor do
        use DomainContract.Component.Live
        contract do
          model do
            attr :text, :string, default: ""
            attr :label, :string, via: &Fixture.Draft.label/0
          end
          render &template/1
          event :change_text, &Fixture.Draft.edit/2
          action :id, &Fixture.Draft.address/1
          #{declarations}
        end
        defp title(label), do: label
        defp template(%{label: _, text: _} = assigns), do: ~H|<label>{title(@label)}<input name="text" value={@text} phx-change="change_text" phx-target={@myself} /></label>|
        #{extra}
      end
      """)
    end

    build = fn -> build(dir) end

    component.("", "")
    assert {output, code} = build.()
    assert code == 0, output

    for {extra, message} <- [
          {"defp unclaimed(assigns), do: ~H|<aside>Undeclared</aside>|",
           "needs a component contract"},
          {"defp template(%{other: true} = assigns), do: ~H|<.live_component module={Fixture.Editor} id=\"extra\" />|",
           "mount the component through its contracted .live entry"},
          {"def handle_event(\"other\", _, s), do: {:noreply, s}",
           "declare transitions instead of handle_event/3"},
          {"def update(%{other: _}, s), do: {:ok, s}", "declare transitions instead of update/2"},
          {"def update_many(pairs), do: Enum.map(pairs, &elem(&1, 1))",
           "declare transitions instead of update_many/1"},
          {"def shortcut(value), do: value", "declare Fixture.Editor.shortcut/1 with action/2"},
          {"def id(:other), do: :other", "declare Fixture.Editor.id/1 with action/2"},
          {"def live(:other), do: :other", "declare Fixture.Editor.live/1 with action/2"},
          {"defmacro shortcut(value), do: value",
           "declare Fixture.Editor.shortcut/1 with action/2"},
          {"def __shortcut__(), do: :ok", "declare Fixture.Editor.__shortcut__/0 with action/2"},
          {"event :other, &Fixture.Draft.edit/2", "undefined function event/2"},
          {"def render(assigns), do: template(assigns)",
           "declare render &template/1 in contract"},
          {"defp template(%{install: s}), do: Phoenix.LiveView.attach_hook(s, :other, :handle_event, fn _, _, s -> {:cont, s} end)",
           "declare transitions instead of attaching a hook"}
        ] do
      component.("", extra)
      assert {error, 1} = build.()
      assert error =~ message, error
    end

    for {declaration, message} <- [
          {~s(event "change_text", &title/1), "duplicate transition"},
          {"action :missing, &Fixture.Draft.unknown/2", "undefined action target"},
          {"render &template/1", "declare exactly one render"},
          {"slot :text", "model attr :text is reserved"},
          {"event :missing, &missing/2", "expected defp missing/2"},
          {"action :missing, &title/2", "expected defp title/2"},
          {"command :load, &Fixture.Draft.edit/2", "invalid contract declaration: command"},
          {"update &title/1", "expected a local function/2"},
          {"notification :saved, &Fixture.Draft.label/0", "function/2"},
          {"notification 7, &Fixture.Draft.edit/2", "invalid contract declaration: notification"},
          {"notification :saved, &missing/2", "expected defp missing/2"},
          {"notification :saved, &Fixture.Draft.edit/2\nnotification \"saved\", &Fixture.Draft.edit/2",
           "duplicate transition"},
          {"update &Fixture.Draft.edit/2\nupdate &Fixture.Draft.edit/2", "duplicate transition"},
          {"defp helper(), do: :ok", "invalid contract declaration"}
        ] do
      component.(declaration, "")
      assert {error, 1} = build.()
      assert error =~ message, error
    end

    component.("notification :saved, &Fixture.Draft.edit/2\nupdate &Fixture.Draft.edit/2", "")

    for {call, message} <- [
          {"Fixture.Draft.edit(value, model)", "bypasses its domain declaration"},
          {"Fixture.Draft.address({value, model})", "bypasses its domain declaration"},
          {"Phoenix.LiveView.send_update(Fixture.Editor, id: value, text: model)",
           "pass declared props"},
          {"Phoenix.LiveView.send_update(Fixture.Editor, id: value, notification: :unknown, payload: model)",
           "send a declared notification"},
          {"Phoenix.LiveView.send_update_after(Fixture.Editor, [id: value, command: :saved, payload: model], 10)",
           "send a declared notification"},
          {"Phoenix.LiveView.send_update(Fixture.Editor, id: value, notification: :saved, payload: model, text: value)",
           "pass declared props"}
        ] do
      File.write!(Path.join(dir, "lib/neighbor.ex"), """
      defmodule Fixture.Neighbor do
        def bypass(value, model), do: #{call}
      end
      """)

      assert {error, 1} = build.()
      assert error =~ message, error
    end

    File.write!(Path.join(dir, "lib/neighbor.ex"), """
    defmodule Fixture.Neighbor do
      def address(id), do: Fixture.Editor.id(id)
      def notify(id, value), do: Phoenix.LiveView.send_update(Fixture.Editor, id: id, notification: :saved, payload: value)
      def notify_later(pid, id, value), do: Phoenix.LiveView.send_update_after(pid, Fixture.Editor, %{id: id, notification: "saved", payload: value}, 10)
    end
    """)

    assert {output, code} = build.()
    assert code == 0, output

    File.write!(Path.join(dir, "lib/view.ex"), """
    defmodule Fixture.View do
      use Phoenix.Component
      def template(assigns), do: ~H|<input phx-change="change_text" name="text" value={@text} />|
    end
    """)

    panel = fn extra ->
      File.write!(Path.join(dir, "lib/panel.ex"), """
      defmodule Fixture.Panel do
        use DomainContract.Component.Html
        contract do
          model do
            attr :text, :string, default: ""
            attr :label, :string, via: &Fixture.Draft.label/0
          end
          render &Fixture.View.template/1
          event :change_text, &Fixture.Draft.edit/2
          action :label, &Fixture.Draft.label/0
        end
        #{extra}
      end
      """)
    end

    host = fn attachment, events ->
      File.write!(Path.join(dir, "lib/host.ex"), """
      defmodule Fixture.Host do
        use DomainContract.LiveView
        #{attachment}
        contract do
          model do
            attr :text, :string, default: ""
          end
          render &template/1
          mount &open/3
          #{events}
        end
        defp open(_, _, socket), do: socket
        defp template(assigns), do: ~H|<Fixture.Panel.html text={@text} />|
      end
      """)
    end

    panel.("")
    binding = "attach_html Fixture.Panel"
    host.(binding, "")
    assert {output, code} = build.()
    assert code == 0, output

    for {extra, message} <- [
          {"def on_mount(_, _, _, s), do: {:cont, s}",
           "declare transitions instead of on_mount/4"},
          {"def html(:other), do: :other", "declare Fixture.Panel.html/1"},
          {"defp domain_contract_render(assigns), do: Fixture.View.template(assigns)",
           "declare transitions instead of domain_contract_render/1"},
          {"action :other, &Fixture.Draft.address/1", "undefined function action/2"}
        ] do
      panel.(extra)
      assert {error, 1} = build.()
      assert error =~ message, error
    end

    panel.("")

    for {attachment, events, reason} <- [
          {"", "", "declare attach_html for Fixture.Panel"},
          {binding <> "\n" <> binding, "", "both handle"},
          {binding, ~s(event "change_text", &Fixture.Draft.edit/2), "both handle"},
          {"attach_html Fixture.Editor", "", "must declare an HTML event or async task"}
        ] do
      host.(attachment, events)
      assert {error, 1} = build.()
      assert error =~ reason, error
    end

    host.(binding, "")

    File.write!(Path.join(dir, "lib/neighbor.ex"), """
    defmodule Fixture.Neighbor do
      def render(assigns), do: Fixture.View.template(assigns)
    end
    """)

    assert {error, 1} = build.()
    assert error =~ "bypasses its domain declaration", error
    File.rm!(Path.join(dir, "lib/neighbor.ex"))
    assert {output, code} = build.()
    assert code == 0, output

    for {extra, message} <- [
          {"use Phoenix.LiveView\ndef render(assigns), do: ~H|<main></main>|",
           "Fixture.Stray.render/1 needs a component contract"},
          {"use Phoenix.Component\ndefp fragment(assigns), do: ~H|<p>stray</p>|",
           "Fixture.Stray.fragment/1 needs a component contract"},
          {"defp fragment(value), do: Phoenix.HTML.raw(value)",
           "Fixture.Stray.fragment/1 needs a component contract"},
          {"def page(conn), do: Phoenix.Controller.html(conn, \"hello\")",
           "Fixture.Stray.page/1 needs a component contract"}
        ] do
      File.write!(Path.join(dir, "lib/stray.ex"), "defmodule Fixture.Stray do\n#{extra}\nend")
      assert {error, 1} = build.()
      assert error =~ message, error
    end

    File.rm!(Path.join(dir, "lib/stray.ex"))
    File.write!(Path.join(dir, "lib/orphan.html.heex"), "<aside>Orphan</aside>")
    assert {error, 1} = build.()
    assert error =~ "HEEx template needs a component contract", error

    File.write!(Path.join(dir, "lib/stray.ex"), """
    defmodule Fixture.Templates do
      use Phoenix.Component
      embed_templates "*"
    end
    defmodule Fixture.Stray do
      use DomainContract.Component.Html
      contract do
        model do end
        render &Fixture.Templates.orphan/1
      end
    end
    """)

    assert {output, code} = build.()
    assert code == 0, output
  end

  @tag :tmp_dir
  test "strict false supports incremental component adoption and protects declared contracts", %{
    tmp_dir: dir
  } do
    on_exit(fn -> File.rm_rf!(dir) end)
    project(dir, strict: false, require_contracts: true)
    File.write!(Path.join(dir, "lib/legacy.html.heex"), "<span>Legacy</span>")

    File.write!(Path.join(dir, "lib/components.ex"), """
    defmodule Fixture.LegacyChild do
      use Phoenix.LiveComponent
      def render(assigns), do: ~H|<i>Legacy child</i>|
    end
    defmodule Fixture.LegacyPage do
      use Phoenix.LiveView
      def render(assigns), do: ~H|<.live_component module={Fixture.LegacyChild} id="child" />|
    end
    defmodule Fixture.LegacyTemplates do
      use Phoenix.Component
      embed_templates "*.heex"
    end
    """)

    contracted = """
    defmodule Fixture.Migrated do
      use DomainContract.Component.Live
      contract do
        model do end
        render &template/1
      end
      defp template(assigns), do: ~H|<.live_component module={Fixture.LegacyChild} id="nested" />|
    end
    """

    file = Path.join(dir, "lib/migrated.ex")
    File.write!(file, contracted)
    assert {output, code} = build(dir)
    assert code == 0, output

    File.write!(
      file,
      String.replace(
        contracted,
        "  defp template",
        "  defp stray(assigns), do: ~H|<p>stray</p>|\n  defp template"
      )
    )

    assert {error, 1} = build(dir)
    assert error =~ "Fixture.Migrated.stray/1 needs a component contract", error
    File.write!(file, contracted)

    extra = Path.join(dir, "lib/extra.ex")

    File.write!(extra, """
    defmodule Fixture.UncheckedParent do
      use Phoenix.Component
      def child(assigns), do: ~H|<.live_component module={Fixture.Migrated} id="bypass" />|
    end
    """)

    assert {error, 1} = build(dir)
    assert error =~ "mount the component through its contracted .live entry", error

    File.write!(extra, """
    defmodule Fixture.Unrelated do
      def fragment, do: Phoenix.HTML.raw("legacy")
      def work, do: :ok
    end
    """)

    assert {error, 1} = build(dir)
    assert error =~ "Fixture.Unrelated.work/0 needs a domain contract", error
    File.rm!(extra)

    project(dir, strict: true, require_contracts: true)
    assert {error, 1} = build(dir)
    assert error =~ "needs a component contract", error
  end

  defp project(dir, options) do
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Fixture.MixProject do
      use Mix.Project
      def project do
        [app: :component_fixture, version: "0.1.0",
         domain_contract: #{inspect(options)},
         compilers: [:boundary] ++ Mix.compilers() ++ [:domain_contract],
         elixirc_options: [tracers: [Mix.Tasks.Compile.DomainContract]]]
      end
    end
    """)
  end

  defp build(dir) do
    System.cmd("mix", ["compile", "--no-deps-check", "--no-prune-code-paths"],
      cd: dir,
      stderr_to_stdout: true,
      env: [{"ERL_LIBS", Path.join(Mix.Project.build_path(), "lib")}, {"ERL_FLAGS", "+S 2:2"}]
    )
  end
end
