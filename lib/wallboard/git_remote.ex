defmodule Wallboard.GitRemote do
  @moduledoc """
  The GitHub repository a folder belongs to, and the branch it is on, read
  from its git files rather than by running git, so the board can ask for
  every session on every redraw. A git worktree's config lives in its main
  checkout, which this follows; its HEAD is its own.
  """

  @doc """
  The folder's origin on GitHub as "owner/name", or nil. An SSH remote
  whose host is an alias, such as `git@github-work:acme/api.git`, counts
  when the `HostName` of that alias in `~/.ssh/config` is github.com.
  """
  def github_repo(folder, home \\ System.user_home())

  def github_repo(nil, _home), do: nil

  def github_repo(folder, home) do
    with {:ok, _own, common} <- git_dirs(Path.expand(folder)),
         {:ok, text} <- File.read(Path.join(common, "config")),
         url when is_binary(url) <- origin_url(text) do
      parse(url) || url |> through_alias(home) |> parse()
    else
      _ -> nil
    end
  end

  @doc """
  The branch the folder is on, read from its HEAD, or nil when HEAD names
  a commit (detached) or the folder is in no checkout. A worktree's HEAD
  is in its own git folder, not the main checkout's.
  """
  def branch(nil), do: nil

  def branch(folder) do
    with {:ok, own, _common} <- git_dirs(Path.expand(folder)),
         {:ok, "ref: refs/heads/" <> name} <- File.read(Path.join(own, "HEAD")) do
      String.trim(name)
    else
      _ -> nil
    end
  end

  @doc ~s("git@github.com:owner/name.git" or "https://github.com/owner/name" to "owner/name".)
  def parse(nil), do: nil

  def parse(url) do
    case Regex.run(~r{github\.com[:/]([\w.-]+)/([\w.-]+?)(?:\.git)?/?$}, String.trim(url)) do
      [_, owner, name] -> owner <> "/" <> name
      _ -> nil
    end
  end

  # An SSH remote's host swapped for the HostName its alias names in the
  # SSH config, so only an alias that leads to github.com is read as GitHub.
  defp through_alias(_url, nil), do: nil

  defp through_alias(url, home) do
    url = String.trim(url)

    with [_, host, path] <-
           Regex.run(~r{^ssh://(?:[^@/]+@)?([^:/]+)(?::\d+)?/(.+)$}, url) ||
             Regex.run(~r{^(?:[^@/:]+@)?([^:/]+):(?!//)(.+)$}, url),
         {:ok, text} <- File.read(Path.join([home, ".ssh", "config"])),
         real when is_binary(real) <- host_name(text, host) do
      real <> ":" <> path
    else
      _ -> nil
    end
  end

  # The first HostName given under a Host line that names this alias.
  defp host_name(text, alias) do
    text
    |> String.split(~r/\R/)
    |> Enum.reduce_while(false, fn line, inside? ->
      case line |> String.trim() |> String.split(~r/[\s=]+/, parts: 2) do
        [key, value] ->
          case String.downcase(key) do
            "host" -> {:cont, alias in String.split(value)}
            "match" -> {:cont, false}
            "hostname" when inside? -> {:halt, String.trim(value)}
            _ -> {:cont, inside?}
          end

        _ ->
          {:cont, inside?}
      end
    end)
    |> case do
      name when is_binary(name) -> name
      _ -> nil
    end
  end

  # The url under [remote "origin"].
  defp origin_url(text) do
    text
    |> String.split(~r/\R/)
    |> Enum.reduce({false, nil}, fn line, {inside?, found} ->
      line = String.trim(line)

      cond do
        found ->
          {inside?, found}

        String.starts_with?(line, "[") ->
          {line =~ ~r/^\[remote\s+"origin"\]$/, nil}

        inside? and line =~ ~r/^url\s*=/ ->
          {inside?, line |> String.split("=", parts: 2) |> List.last()}

        true ->
          {inside?, nil}
      end
    end)
    |> elem(1)
  end

  # Walks up from the folder to the nearest .git: a folder in a checkout, or
  # a file ("gitdir: ...") in a worktree. Returns the checkout's own git
  # folder, which holds its HEAD, and the shared one its commondir leads to,
  # which holds the config: {:ok, own, common}.
  defp git_dirs(dir) do
    dot_git = Path.join(dir, ".git")

    cond do
      File.dir?(dot_git) ->
        {:ok, dot_git, dot_git}

      File.regular?(dot_git) ->
        with {:ok, "gitdir:" <> gitdir} <- File.read(dot_git) do
          gitdir = gitdir |> String.trim() |> Path.expand(dir)

          common =
            case File.read(Path.join(gitdir, "commondir")) do
              {:ok, rel} -> rel |> String.trim() |> Path.expand(gitdir)
              _ -> gitdir
            end

          {:ok, gitdir, common}
        end

      Path.dirname(dir) == dir ->
        :error

      true ->
        git_dirs(Path.dirname(dir))
    end
  end
end
