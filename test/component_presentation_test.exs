defmodule DomainContract.ComponentPresentationTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]

  defmodule Card do
    use Phoenix.Component

    defmacro __using__(_) do
      quote do
        contract do
          model do
            attr(:title, :string, prop: true)
            attr(:suffix, :string, prop: true, default: "!")
            attr(:heading, :string, from: [:title, :suffix], via: &Card.heading/2)
            attr(:rest, :global, prop: true)
          end

          slot(:inner_block, required: true)
          slot(:detail)
          render &Card.template/1
        end
      end
    end

    def heading(title, suffix), do: title <> suffix

    def template(assigns) do
      ~H"""
      <section {@rest}>
        <h1>{@heading}</h1>
        {render_slot(@inner_block, @title)}
        <aside :if={@detail != []}>{render_slot(@detail)}</aside>
      </section>
      """
    end
  end

  defmodule HtmlCard do
    use DomainContract.Component.Html
    use Card
  end

  defmodule LiveCard do
    use DomainContract.Component.Live
    use Card
  end

  defmodule Screen do
    use Phoenix.Component

    def html(assigns) do
      ~H"""
      <HtmlCard.html :let={title} title={@title} data-section="workspace">
        <b>{title}</b>
        <:detail>{@detail}</:detail>
      </HtmlCard.html>
      """
    end

    def live(assigns) do
      ~H"""
      <LiveCard.live :let={title} id="workspace" title={@title} data-section="workspace">
        <b>{title}</b>
        <:detail>{@detail}</:detail>
      </LiveCard.live>
      """
    end
  end

  test "the same contract and template render props, derived fields and slots through either adapter" do
    assigns = %{title: "Workspace", detail: "Details"}
    html = render_component(&Screen.html/1, assigns)
    assert html =~ ~s(<section data-section="workspace">)
    assert html =~ "<h1>Workspace!</h1>"
    assert html =~ "<b>Workspace</b>"
    assert html =~ "<aside>Details</aside>"
    assert render_component(&Screen.live/1, assigns) == html
  end
end
