defmodule Monitorex.EventErrorTest do
  use ExUnit.Case, async: true
  doctest Monitorex.Event, only: [error?: 1]
end
