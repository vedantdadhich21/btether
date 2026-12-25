package com.vedantdadhich.btether;

import android.content.Context;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.StateListDrawable;
import android.inputmethodservice.InputMethodService;
import android.os.Handler;
import android.os.Looper;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.LinearLayout;

import java.util.ArrayList;
import java.util.List;

/**
 * Minimal QWERTY keyboard shipped inside btether.
 *
 * Purpose: Android 10+ only lets the focused app — or the selected default IME — read the
 * clipboard in the background. When the user selects "btether" as their keyboard, the package
 * may legally observe clipboard changes from any app, and BtetherService forwards them to the
 * Mac automatically (no per-copy tap, no adb grants). Switching back to another keyboard stops
 * background clipboard reads again; the focused-app and one-tap paths keep working.
 *
 * The keyboard itself is deliberately simple and dependency-free (programmatic views): letters,
 * a number row, shift/caps, backspace with repeat, space, punctuation, enter/editor action,
 * a keyboard picker button and a hide button.
 */
public class BtetherIme extends InputMethodService {
    private static final int KEY_BG = 0xFFFFFFFF;
    private static final int KEY_BG_PRESSED = 0xFFD3D7E0;
    private static final int MOD_BG = 0xFFC9CEDA;
    private static final int MOD_BG_PRESSED = 0xFFAEB6C6;
    private static final int MOD_BG_ACTIVE = 0xFF8E99AE;
    private static final int ENTER_BG = 0xFF00897B;
    private static final int ENTER_BG_PRESSED = 0xFF00695C;
    private static final int TEXT_DARK = 0xFF14161A;
    private static final int TEXT_WHITE = 0xFFFFFFFF;

    private final List<Button> letterKeys = new ArrayList<>();
    private final Handler repeatHandler = new Handler(Looper.getMainLooper());
    private Button shiftButton;
    private boolean shift;
    private boolean capsLock;

    private final Runnable repeatRunnable = new Runnable() {
        @Override
        public void run() {
            deleteBackward();
            repeatHandler.postDelayed(this, 55L);
        }
    };

    // ------------------------------------------------------------------ lifecycle

    @Override
    public View onCreateInputView() {
        letterKeys.clear();
        shift = false;
        capsLock = false;

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(0xFFE3E5EB);
        int pad = dp(4);
        root.setPadding(pad, pad, pad, pad);

        root.addView(letterRow("1234567890".toCharArray(), 1f, false));
        root.addView(letterRow("qwertyuiop".toCharArray(), 1f, true));
        root.addView(letterRow("asdfghjkl".toCharArray(), 1f, true));
        root.addView(bottomLetterRow());
        root.addView(actionRow());
        return root;
    }

    @Override
    public void onStartInputView(EditorInfo attribute, boolean restarting) {
        super.onStartInputView(attribute, restarting);
        shift = false;
        capsLock = false;
        refreshCase();
    }

    @Override
    public void onFinishInputView(boolean finishingInput) {
        repeatHandler.removeCallbacks(repeatRunnable);
        super.onFinishInputView(finishingInput);
    }

    // ------------------------------------------------------------------ keyboard construction

    private int dp(float v) {
        return (int) (v * getResources().getDisplayMetrics().density + 0.5f);
    }

    private Drawable rounded(int color) {
        GradientDrawable g = new GradientDrawable();
        g.setColor(color);
        g.setCornerRadius(dp(6f));
        return g;
    }

    private Drawable keyBackground(int normal, int pressed) {
        StateListDrawable s = new StateListDrawable();
        s.addState(new int[]{android.R.attr.state_pressed}, rounded(pressed));
        s.addState(new int[]{}, rounded(normal));
        return s;
    }

    private Button makeKey(String label, int bg, int pressedBg, int textColor, int textSizeSp) {
        Button b = new Button(this);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextSize(textSizeSp);
        b.setTextColor(textColor);
        b.setBackground(keyBackground(bg, pressedBg));
        b.setPadding(0, 0, 0, 0);
        b.setMinimumWidth(0);
        b.setMinimumHeight(0);
        b.setMinWidth(0);
        b.setMinHeight(0);
        return b;
    }

    private LinearLayout.LayoutParams keyParams(float weight, boolean lastInRow) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(54f), weight);
        lp.leftMargin = dp(2f);
        lp.rightMargin = lastInRow ? dp(2f) : 0;
        lp.topMargin = dp(2f);
        lp.bottomMargin = dp(2f);
        return lp;
    }

    private LinearLayout rowBase() {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setLayoutParams(new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        return row;
    }

    /** A row of single-character keys. Number rows pass commitDigit=true (no shift/case). */
    private LinearLayout letterRow(char[] keys, float weight, boolean trackCase) {
        LinearLayout row = rowBase();
        for (int i = 0; i < keys.length; i++) {
            final char c = keys[i];
            Button b;
            if (trackCase) {
                b = makeKey(String.valueOf(c), KEY_BG, KEY_BG_PRESSED, TEXT_DARK, 19);
                b.setTag(c);
                letterKeys.add(b);
                b.setOnClickListener(new View.OnClickListener() {
                    @Override
                    public void onClick(View v) {
                        commitLetter(c);
                    }
                });
            } else {
                b = makeKey(String.valueOf(c), KEY_BG, KEY_BG_PRESSED, TEXT_DARK, 17);
                b.setOnClickListener(new View.OnClickListener() {
                    @Override
                    public void onClick(View v) {
                        commitText(String.valueOf(c));
                    }
                });
            }
            row.addView(b, keyParams(weight, i == keys.length - 1));
        }
        return row;
    }

    /** Shift | z x c v b n m | backspace */
    private LinearLayout bottomLetterRow() {
        LinearLayout row = rowBase();
        char[] letters = "zxcvbnm".toCharArray();

        shiftButton = makeKey("Shift", MOD_BG, MOD_BG_PRESSED, TEXT_DARK, 13);
        shiftButton.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (capsLock) {
                    capsLock = false;
                    shift = false;
                } else {
                    shift = !shift;
                }
                refreshCase();
            }
        });
        shiftButton.setOnLongClickListener(new View.OnLongClickListener() {
            @Override
            public boolean onLongClick(View v) {
                capsLock = !capsLock;
                shift = false;
                refreshCase();
                return true;
            }
        });
        row.addView(shiftButton, keyParams(1.5f, false));

        for (int i = 0; i < letters.length; i++) {
            final char c = letters[i];
            Button b = makeKey(String.valueOf(c), KEY_BG, KEY_BG_PRESSED, TEXT_DARK, 19);
            b.setTag(c);
            letterKeys.add(b);
            b.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    commitLetter(c);
                }
            });
            row.addView(b, keyParams(1f, false));
        }

        Button back = makeKey("⌫", MOD_BG, MOD_BG_PRESSED, TEXT_DARK, 17);
        back.setOnTouchListener(new View.OnTouchListener() {
            @Override
            public boolean onTouch(View v, MotionEvent event) {
                switch (event.getActionMasked()) {
                    case MotionEvent.ACTION_DOWN:
                        v.setPressed(true);
                        deleteBackward();
                        repeatHandler.postDelayed(repeatRunnable, 380L);
                        return true;
                    case MotionEvent.ACTION_UP:
                    case MotionEvent.ACTION_CANCEL:
                        v.setPressed(false);
                        repeatHandler.removeCallbacks(repeatRunnable);
                        return true;
                    default:
                        return false;
                }
            }
        });
        row.addView(back, keyParams(1.5f, true));
        return row;
    }

    /** Hide | , | Space | . | IME | Enter */
    private LinearLayout actionRow() {
        LinearLayout row = rowBase();

        Button hide = makeKey("Hide", MOD_BG, MOD_BG_PRESSED, TEXT_DARK, 12);
        hide.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                requestHideSelf(0);
            }
        });
        row.addView(hide, keyParams(1.2f, false));

        row.addView(textKey(",", 1f, false), keyParams(1f, false));

        Button space = makeKey("space", KEY_BG, KEY_BG_PRESSED, 0xFF616161, 13);
        space.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                commitText(" ");
            }
        });
        row.addView(space, keyParams(4.2f, false));

        row.addView(textKey(".", 1f, false), keyParams(1f, false));

        Button picker = makeKey("IME", MOD_BG, MOD_BG_PRESSED, TEXT_DARK, 12);
        picker.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                InputMethodManager imm =
                        (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                if (imm != null) imm.showInputMethodPicker();
            }
        });
        row.addView(picker, keyParams(1.2f, false));

        Button enter = makeKey("Enter", ENTER_BG, ENTER_BG_PRESSED, TEXT_WHITE, 13);
        enter.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                commitEnter();
            }
        });
        row.addView(enter, keyParams(1.6f, true));
        return row;
    }

    private Button textKey(final String text, float weight, boolean unused) {
        Button b = makeKey(text, KEY_BG, KEY_BG_PRESSED, TEXT_DARK, 17);
        b.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                commitText(text);
            }
        });
        return b;
    }

    // ------------------------------------------------------------------ input actions

    private void refreshCase() {
        boolean upper = shift || capsLock;
        for (Button b : letterKeys) {
            Object tag = b.getTag();
            if (tag instanceof Character) {
                char c = (Character) tag;
                b.setText(String.valueOf(upper ? Character.toUpperCase(c) : c));
            }
        }
        if (shiftButton != null) {
            shiftButton.setText(capsLock ? "CAPS" : "Shift");
            shiftButton.setBackground(keyBackground(
                    upper ? MOD_BG_ACTIVE : MOD_BG,
                    upper ? MOD_BG_ACTIVE : MOD_BG_PRESSED));
            shiftButton.setTextColor(upper ? TEXT_WHITE : TEXT_DARK);
        }
    }

    private void commitLetter(char lower) {
        char c = (shift || capsLock) ? Character.toUpperCase(lower) : lower;
        commitText(String.valueOf(c));
        if (shift && !capsLock) {
            shift = false;
            refreshCase();
        }
    }

    private void commitText(String text) {
        InputConnection ic = getCurrentInputConnection();
        if (ic == null) return;
        ic.commitText(text, 1);
    }

    private void deleteBackward() {
        InputConnection ic = getCurrentInputConnection();
        if (ic == null) return;
        try {
            CharSequence selected = ic.getSelectedText(0);
            if (selected != null && selected.length() > 0) {
                ic.commitText("", 1);
                return;
            }
        } catch (Throwable ignored) {
        }
        if (!ic.deleteSurroundingText(1, 0)) {
            ic.sendKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DEL));
            ic.sendKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_DEL));
        }
    }

    private void commitEnter() {
        InputConnection ic = getCurrentInputConnection();
        if (ic == null) return;
        EditorInfo ei = getCurrentInputEditorInfo();
        int action = ei == null ? EditorInfo.IME_ACTION_NONE
                : (ei.imeOptions & EditorInfo.IME_MASK_ACTION);
        if (action != EditorInfo.IME_ACTION_NONE
                && action != EditorInfo.IME_ACTION_UNSPECIFIED
                && ic.performEditorAction(action)) {
            return;
        }
        ic.commitText("\n", 1);
    }
}
