defmodule MingaAgent.Session.JobLedgerLaws do
  # Lynx runs Lake in an external process for each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaAgent.Session.JobLedger
  alias MingaAgent.Session.JobLedger.Record

  @moduletag timeout: 120_000

  laws "a record cannot borrow the next job's identity" do
    # Identity belongs to the ledger. A mismatched entry must be rejected without consulting its payload codec.
    cutoff(&Record.decode/1)

    law(next_job_id_is_reserved(),
      expects: JobLedger.decode(snapshot()) === {:error, :invalid_job_ledger},
      proof: ~LEAN"""
      have digit : Int.repr 1 = "1" := by
        rw [Int.repr_eq_ite, if_pos (by decide), Nat.repr_eq_ofList_toDigits,
          Nat.toDigits_of_lt_base (by decide)]
        rw [show (Int.toNat 1).digitChar = '1' from Nat.digitChar_eq_one.mpr rfl]
      cbv
      simp only [digit]
      cbv
      """
    )
  end

  defp snapshot do
    record = %{
      "id" => "job-2",
      "epoch" => 1,
      "command" => "first",
      "cwd" => "/",
      "background" => true,
      "timeout_secs" => 30,
      "status" => %{"state" => "running"},
      "started_at" => "2026-01-01T00:00:00Z",
      "finished_at" => nil,
      "notice" => "none",
      "output_ref" => nil,
      "preview" => nil
    }

    %{"version" => 1, "next_seq" => 2, "records" => [%{"seq" => 1, "record" => record}]}
  end
end
