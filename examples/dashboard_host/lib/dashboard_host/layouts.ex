defmodule DashboardHost.Layouts do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <link rel="icon" type="image/svg+xml" href="/loom-assets/v1/favicon.svg" />
        <title>{assigns[:page_title] || "Loom"}</title>
        <link rel="stylesheet" href="/loom-assets/v1/dashboard.css" />
        <link rel="stylesheet" href="/assets/demo.css" />
        <script defer src="/assets/app.js">
        </script>
      </head>
      <body>
        <div class="demo-banner">
          <span>DEMO WORKSPACE · deterministic fixtures · no paid agents</span>
          <form method="post" action="/demo/runs">
            <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
            <button type="submit">Start a sample run ↗</button>
          </form>
        </div>
        {@inner_content}
      </body>
    </html>
    """
  end
end
