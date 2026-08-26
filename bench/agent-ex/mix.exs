defmodule Minagent.MixProject do
  use Mix.Project

  def project do
    [
      app: :minagent_ex,
      version: "0.1.0",
      elixir: "~> 1.14",
      escript: escript(),
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:inets, :ssl, :public_key]]
  end

  defp escript do
    [
      main_module: Minagent,
      name: "minagent-ex",
      emu_args: "+S 2:2 +sbwt none +sbwtdcpu none +sbwtdio none"
    ]
  end

  defp deps do
    [{:jason, "~> 1.4"}]
  end
end
