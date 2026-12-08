defmodule RomacsJabber.Store.SQL do
  @moduledoc """
  Thin SQLite execution and transaction helpers over Exqlite.Sqlite3.
  """

  alias Exqlite.Sqlite3

  @spec exec!(Sqlite3.db(), String.t()) :: :ok
  def exec!(conn, sql) do
    :ok = Sqlite3.execute(conn, sql)
  end

  @spec run!(Sqlite3.db(), String.t(), list()) :: :ok
  def run!(conn, sql, params) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)

    try do
      :ok = Sqlite3.bind(stmt, params)
      :done = Sqlite3.step(conn, stmt)
      :ok
    after
      _ = Sqlite3.release(conn, stmt)
    end
  end

  @spec query_all(Sqlite3.db(), String.t(), list()) :: [list()]
  def query_all(conn, sql, params) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)

    try do
      :ok = Sqlite3.bind(stmt, params)
      {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
      rows
    after
      _ = Sqlite3.release(conn, stmt)
    end
  end

  @spec with_tx(Sqlite3.db(), (-> result)) :: result when result: var
  def with_tx(conn, fun) when is_function(fun, 0) do
    exec!(conn, "BEGIN IMMEDIATE")

    try do
      res = fun.()
      exec!(conn, "COMMIT")
      res
    rescue
      e ->
        _ = Sqlite3.execute(conn, "ROLLBACK")
        reraise e, __STACKTRACE__
    end
  end
end
