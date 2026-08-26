defmodule MinagentEx.MixProject do
  use Mix.Project

  def project do
    [
      app: :minagent_ex,
      version: "0.1.0",
      elixir: "~> 1.14",
      escript: [main_module: Minagent, name: "minagent-ex", emu_args: "+S 2:2 +sbwt none +sbwtdcpu none +sbwtdio none"],
      deps: [{:jason, "~> 1.4"}]
    ]
  end

  def application do
    [extra_applications: [:inets, :ssl, :public_key]]
  end
end
