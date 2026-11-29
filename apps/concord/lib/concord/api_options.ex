defmodule Concord.APIOptions do
  @moduledoc false

  alias Concord.Engine
  alias Concord.Engine.{Local, Turso}

  def cluster(opts), do: Engine.with_engine(opts, Engine.default_module())
  def local(opts), do: Engine.with_engine(opts, Local)
  def turso(opts), do: Engine.with_engine(opts, Turso)
end
