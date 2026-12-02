package com.autozhuyin.android

import android.app.Activity
import android.app.AlertDialog
import android.os.Bundle
import android.util.TypedValue
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.ArrayAdapter
import android.widget.LinearLayout
import android.widget.ListView
import android.widget.TextView
import com.autozhuyin.core.UserHistory

/**
 * 學到的詞: the candidates the user picked, so that one can be forgotten (same as the
 * desktop versions). The history is the keyboard's own (same process), so a change takes
 * effect at once.
 */
class LearnedWordsActivity : Activity() {
    private lateinit var adapter: ArrayAdapter<String>
    private lateinit var summary: TextView
    private var rows: List<UserHistory.Learned> = emptyList()

    private fun dp(v: Int) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), resources.displayMetrics).toInt()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        title = "學到的詞"
        val note = TextView(this).apply {
            text = NOTE
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setPadding(0, 0, 0, dp(6))
        }
        summary = TextView(this).apply { setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f) }
        adapter = ArrayAdapter(this, android.R.layout.simple_list_item_1, ArrayList<String>())
        val list = ListView(this).apply {
            adapter = this@LearnedWordsActivity.adapter
            setOnItemClickListener { _, _, position, _ -> forget(position) }
        }
        setContentView(LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(16), dp(20), dp(16))
            addView(note)
            addView(summary)
            addView(list, LinearLayout.LayoutParams(MATCH_PARENT, 0, 1f))
        }, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
        summary.text = "載入中…"
    }

    override fun onResume() {
        super.onResume()
        Models.load(this) { runOnUiThread { reload() } }
    }

    private fun reload() {
        rows = Models.classifier?.history?.learned() ?: emptyList()
        adapter.clear()
        adapter.addAll(rows.map { "${it.phrase}　${it.reading.replace("-", " ")}　%.1f 次".format(it.count) })
        summary.text = "共 ${rows.size} 個，點一下可以忘記"
    }

    private fun forget(index: Int) {
        val row = rows.getOrNull(index) ?: return
        AlertDialog.Builder(this)
            .setMessage("忘記「${row.phrase}」？")
            .setPositiveButton("忘記") { _, _ ->
                Models.classifier?.history?.remove(row.reading, row.phrase)
                reload()
            }
            .setNegativeButton("取消", null)
            .show()
    }

    companion object {
        private const val NOTE = "你選過的候選字，下次會排在前面。很久沒再選的會自動淡化：之後每選 500 次別的字，次數減半，少於 0.5 次就忘記。"
    }
}
