defmodule Hotcode.Semver do
  @moduledoc """
  Classifies a version change of an OTP application (typically a dependency bump) by
  [semantic versioning](https://semver.org), so a patch can say what kind of change it carries
  and the node can refuse the kind that is not safe to hot-load without someone saying so.

  | kind | from → to | hot-loadable |
  |---|---|---|
  | `:patch` | `1.4.2 → 1.4.3` | yes: bug fixes, no API change by contract |
  | `:minor` | `1.4.2 → 1.5.0` | yes: additions only, by contract |
  | `:prerelease` | `1.5.0-rc.1 → 1.5.0-rc.2`, or any pre-release involved | yes, with a warning: no stability promise |
  | `:major` | `1.4.2 → 2.0.0` | **only if the signers accept it**: breaking changes by contract |
  | `:downgrade` | `1.5.0 → 1.4.2` | **only if the signers accept it** |
  | `:unknown` | a version that is not valid semver | **only if the signers accept it** |

  Before 1.0.0 semver promises nothing, so `0.4.x → 0.5.0` is classified `:major`: in the 0.x
  line a minor bump is the breaking one.

  Semver is a promise by the dependency's author, not a proof. It is the right default for
  *whether to ask for confirmation*; it does not replace reading the changelog.
  """

  @type kind :: :same | :patch | :minor | :prerelease | :major | :downgrade | :unknown

  @spec classify(String.t() | nil, String.t()) :: kind()
  def classify(from, to) when is_binary(from) and is_binary(to) do
    with {:ok, a} <- Version.parse(from),
         {:ok, b} <- Version.parse(to) do
      kind(Version.compare(a, b), a, b)
    else
      _ -> :unknown
    end
  end

  # not previously known (a new application): nothing to compare against
  def classify(nil, _to), do: :same
  def classify(_from, _to), do: :unknown

  defp kind(:eq, _a, _b), do: :same
  defp kind(:gt, _a, _b), do: :downgrade

  defp kind(:lt, a, b) do
    if a.pre != [] or b.pre != [], do: prerelease_kind(a, b), else: release_kind(a, b)
  end

  defp prerelease_kind(a, b), do: if(a.major == b.major, do: :prerelease, else: :major)

  defp release_kind(a, b) do
    cond do
      a.major != b.major -> :major
      a.major == 0 and a.minor != b.minor -> :major
      a.minor != b.minor -> :minor
      true -> :patch
    end
  end

  @doc "Kinds that need the signers' explicit acceptance."
  def needs_acceptance?(kind), do: kind in [:major, :downgrade, :unknown]
end
