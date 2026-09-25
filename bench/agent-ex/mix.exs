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
      path: "build/minagent-ex",
      # Footprint tuning (§11): one scheduler + one dirty scheduler of each
      # kind (the agent is IO-bound), no scheduler busy-wait, and small
      # process/port tables (defaults reserve for 262k processes; a 12-agent
      # fleet uses ~200). Worth ~20MB PSS vs untuned defaults.
      emu_args:
        "+S 1:1 +SDcpu 1:1 +SDio 1 +sbwt none +sbwtdcpu none +sbwtdio none +P 4096 +Q 1024"
    ]
  end

  defp deps do
    [{:jason, "~> 1.4"}]
  end
end
