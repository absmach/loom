# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Users do
  @moduledoc """
  The people and agents a server knows by name, from one file:

      # name            role      token
      ana@example.com   operator  4b1c...
      release-agent     member    9f02...
      auditor           viewer    77de...

  A `viewer` reads, a `member` may also do what an application token may, and an
  `operator` what the operator token may. What a user does is recorded under their name.
  The token is at least 32 characters; it works for the API, and to sign in to the
  dashboard. Two lines with the same name and role give a user two tokens, to rotate one.

  The file is read again on every use, so a removed line ends the user's access and
  their dashboard sessions at once. A line with a mistake admits nobody; the others
  keep working.
  """

  @kinds %{"viewer" => "viewer", "member" => "app", "operator" => "operator"}
  # Names of the server's own actors.
  @reserved ~w(app worker operator folder loom)
  @limit 1_000
  @session "loom dashboard session"
  @session_seconds 30 * 24 * 3600

  @doc """
  The file's users as `{:ok, users, problems}`, or `{:error, sentence}` if it cannot be
  read. A user has `:name`, `:role`, `:kind` (for `Loom.Server.Service.Policy`) and `:token`.
  """
  def read(file) do
    case File.read(file) do
      {:ok, content} ->
        {users, problems} =
          content
          |> String.split(["\r\n", "\n"])
          |> Enum.with_index(1)
          |> Enum.reduce({[], []}, &line/2)

        {:ok, Enum.reverse(users), Enum.reverse(problems)}

      {:error, reason} ->
        {:error, "cannot be read (#{:file.format_error(reason)})"}
    end
  end

  defp line({text, number}, {users, problems}) do
    case String.split(text) do
      [] ->
        {users, problems}

      ["#" <> _ | _] ->
        {users, problems}

      fields ->
        # The token never appears in a message.
        case user(fields, users) do
          {:ok, user} -> {[user | users], problems}
          {:error, problem} -> {users, ["line #{number} #{problem}" | problems]}
        end
    end
  end

  defp user([name, role, token], users) do
    cond do
      not (name =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._@+-]{0,127}\z/) ->
        {:error, "needs a name of letters, digits and . _ @ + -"}

      name in @reserved ->
        {:error, "uses a name the server needs itself: #{name}"}

      not is_map_key(@kinds, role) ->
        {:error, "needs the role viewer, member or operator"}

      not (token =~ ~r/\A[!-~]{32,4096}\z/) ->
        {:error, "needs a token of at least 32 characters"}

      Enum.any?(users, &(&1.name == name and &1.role != role)) ->
        {:error, "gives #{name} a second role"}

      Enum.any?(users, &(&1.token == token)) ->
        {:error, "repeats a token"}

      length(users) >= @limit ->
        {:error, "is beyond the limit of #{@limit} users"}

      true ->
        {:ok, %{name: name, role: role, kind: @kinds[role], token: token}}
    end
  end

  defp user(_, _), do: {:error, "must be a name, a role and a token"}

  @doc "The user with `token`, or `:error`."
  def authenticate(nil, _), do: :error

  def authenticate(file, token) when is_binary(token),
    do: find(file, &Plug.Crypto.secure_compare(&1.token, token))

  @doc """
  A dashboard session for the user with `token`: `{:ok, user, session}` or `:error`.

  It is signed with that token, so it survives a restart of the server, and ends when
  the token is removed from the file or after 30 days.
  """
  def sign_in(file, token) do
    with {:ok, user} <- authenticate(file, token) do
      id = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

      {:ok, user,
       Base.url_encode64(user.name, padding: false) <>
         "." <> Plug.Crypto.sign(user.token, @session, id, max_age: @session_seconds)}
    end
  end

  @doc "The user a session is for and its ID, as `{:ok, user, id}`, or `:error`."
  def session(file, session) when is_binary(file) and is_binary(session) do
    with [name, signed] <- String.split(session, ".", parts: 2),
         {:ok, name} <- Base.url_decode64(name, padding: false),
         {:ok, user} <- find(file, &(&1.name == name and id(&1, signed) != nil)) do
      {:ok, user, id(user, signed)}
    else
      _ -> :error
    end
  end

  def session(_, _), do: :error

  defp id(user, signed) do
    case Plug.Crypto.verify(user.token, @session, signed, max_age: @session_seconds) do
      {:ok, id} -> id
      _ -> nil
    end
  end

  defp find(file, match) do
    with {:ok, users, _} <- read(file),
         user when user != nil <- Enum.find(users, match) do
      {:ok, user}
    else
      _ -> :error
    end
  end
end
