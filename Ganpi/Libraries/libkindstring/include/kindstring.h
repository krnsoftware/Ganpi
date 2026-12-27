#ifndef KINDSTRING_H
#define KINDSTRING_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * libkindstring
 *
 * 文字インデックスと範囲は拡張書記素クラスタ単位とする。
 * UTF-8データの入出力と容量の指定はバイト単位とする。
 * UTF-8は正規化せず、NUL終端を要求しない。埋め込みNULも許容する。
 * 読み取りは内部状態を変更しない。ライブラリ内部で排他制御は行わない。
 * 同一ハンドルに対する書き込みと他のアクセスは、利用側で排他する。
 *
 * ステータスを返す関数では、特記のない限りKINDSTRING_OK以外の
 * 場合に文字列の内容、出力引数および出力バッファを変更しない。
 * 特記のないNULLハンドル・NULL出力引数は不正な引数とする。
 * 不正なUTF-8、範囲外、容量不足等はエラーとして返す。
 */

// 主たる文字列型。内部構造は非公開とする。
typedef struct kindstring kindstring;

// 半開区間 [start, end)。0 <= start <= end <= kindstring_count。
typedef struct {
    size_t start;
    size_t end;
} kindstring_range;

// 読み取り専用のUTF-8データ。メモリの所有権を持たない。
// byte_countが0の場合はdataにNULLを指定できる。
typedef struct {
    const uint8_t *data;
    size_t byte_count;
} kindstring_utf8;

// 利用側で確保した出力バッファ。byte_countは成功時の出力値。
// capacityが0の場合はdataにNULLを指定できる。
typedef struct {
    uint8_t *data;
    size_t capacity;
    size_t byte_count;
} kindstring_utf8_buffer;

typedef enum {
    KINDSTRING_OK = 0,
    KINDSTRING_NOT_FOUND,
    KINDSTRING_INVALID_ARGUMENT,
    KINDSTRING_INVALID_UTF8,
    KINDSTRING_OUT_OF_RANGE,
    KINDSTRING_OVERFLOW,
    KINDSTRING_NO_MEMORY,
    KINDSTRING_BUFFER_TOO_SMALL
} kindstring_status;

typedef enum {
    KINDSTRING_FORWARD = 0,
    KINDSTRING_BACKWARD
} kindstring_direction;

// 編集結果。old_utf8はold_rangeの実データの独立したコピー。
// old_utf8のメモリはkindstring_edit_result_disposeで解放する。
// 所有権を持つ編集結果を浅く複製して二重に解放してはならない。
typedef struct {
    kindstring_range old_range;
    kindstring_range new_range;
    kindstring_utf8 old_utf8;
} kindstring_edit_result;

// scanで検出した真正なASCII文字とその文字インデックス。
typedef struct {
    size_t index;
    uint8_t ascii;
} kindstring_scan_result;

// scanでエスケープ処理を行わない場合の指定値。
#define KINDSTRING_NO_ESCAPE (-1)


/* 生成・破棄 */

// UTF-8データをコピーして文字列を生成する。空文字列も生成できる。
// 成功時に得たハンドルはkindstring_destroyで破棄する。
kindstring_status kindstring_create(kindstring_utf8 input,
                                    kindstring **out);

// 文字列を破棄する。NULLの場合は何もしない。
void kindstring_destroy(kindstring *string);

// 文字列を独立したハンドルに複製する。
kindstring_status kindstring_clone(const kindstring *string,
                                   kindstring **out);


/* 容量管理 */

// 内部の各配列の容量を現在の内容に必要な最小容量まで縮小する。
// 文字列の内容は変更しない。空文字列でも末尾オフセットは保持する。
// メモリ確保に失敗した場合、一部の配列の容量のみ変化することがある。
kindstring_status kindstring_shrink_to_fit(kindstring *string);


/* 情報取得 */

// これら2関数には有効なハンドルを渡すこと。
size_t kindstring_count(const kindstring *string);
size_t kindstring_byte_count(const kindstring *string);

// 指定範囲のUTF-8データのバイト数を取得する。
kindstring_status kindstring_range_byte_count(const kindstring *string,
                                              kindstring_range range,
                                              size_t *out_byte_count);


/* データ取得 */

// 指定範囲のUTF-8データを利用側のバッファにコピーする。
// NUL終端は追加しない。容量不足時は部分的なコピーを行わない。
// 成功時、buffer->byte_countに実際にコピーしたバイト数を格納する。
kindstring_status kindstring_copy_utf8(const kindstring *string,
                                       kindstring_range range,
                                       kindstring_utf8_buffer *buffer);


/* 編集 */

// rangeをreplacementで置換する。空範囲は挿入、空の置換データは削除。
// 書記素境界の変化を含めて実際に影響を受けた編集前・後の範囲を返す。
// 両範囲の外側のUTF-8データと書記素境界は変化しない。
// resultがNULLでなければ、old_rangeのUTF-8データのコピーも返す。
// resultがNULLの場合、変更前データのコピーは作成しない。
// resultを再利用する場合は、未解放のold_utf8がないことを確認する。
kindstring_status kindstring_replace(kindstring *string,
                                     kindstring_range range,
                                     kindstring_utf8 replacement,
                                     kindstring_edit_result *result);

// 編集結果のold_utf8だけを解放し、空にする。
// result自身のメモリは解放しない。NULLの場合は何もしない。
// 成功したreplaceの結果、またはゼロ初期化した結果に対して使用する。
void kindstring_edit_result_dispose(kindstring_edit_result *result);


/* 検索・比較 */

// 指定範囲内にあるneedleの完全一致を検索する。
// 前方は最も小さい開始位置、後方は最も大きい開始位置を選ぶ。
// 一致の始点・終点は書記素境界と一致する必要がある。
// 空のneedleは不正な引数とする。一致なしはKINDSTRING_NOT_FOUND。
kindstring_status kindstring_find(const kindstring *string,
                                  kindstring_range range,
                                  kindstring_utf8 needle,
                                  kindstring_direction direction,
                                  kindstring_range *out_range);

// 指定範囲と外部UTF-8データをバイト列として辞書順比較する。
// out_orderには範囲の方が小さければ-1、等しければ0、大きければ1を返す。
// 空の文字列も比較できる。
kindstring_status kindstring_compare(const kindstring *string,
                                     kindstring_range range,
                                     kindstring_utf8 other,
                                     int *out_order);

// 2つの指定範囲をコピーせずに比較する。同一ハンドルでもよい。
// out_orderの規約はkindstring_compareと同じ。
kindstring_status kindstring_compare_ranges(const kindstring *left,
                                            kindstring_range left_range,
                                            const kindstring *right,
                                            kindstring_range right_range,
                                            int *out_order);


/* 字句走査 */

// 指定範囲を前方に走査し、targetsのいずれかに一致するASCII文字を検出する。
// targetsはASCII文字の集合として扱う。0x80以上の値は不正。
// escapeはASCII値またはKINDSTRING_NO_ESCAPEを指定する。
// エスケープ文字とその直後の1書記素クラスタは検出しない。
// 走査範囲の先頭ではエスケープされていないものとして開始する。
// 検出なしはKINDSTRING_NOT_FOUND。
kindstring_status kindstring_scan(const kindstring *string,
                                  kindstring_range range,
                                  kindstring_utf8 targets,
                                  int escape,
                                  kindstring_scan_result *out);

// allowedに含まれるASCII文字の連続を指定方向に読み飛ばす。
// allowedに0x80以上の値を含めることはできない。
// include_non_asciiがtrueなら非ASCIIバイトを含む書記素クラスタも許容する。
// CRLFは単独ASCII文字でも非ASCII文字でもないため読み飛ばさない。
// 前方はrange.startから、後方はrange.endの直前から開始する。
// 成功時に読み飛ばした半開区間を返す。0文字の場合は空範囲となる。
kindstring_status kindstring_skip(const kindstring *string,
                                  kindstring_range range,
                                  kindstring_utf8 allowed,
                                  bool include_non_ascii,
                                  kindstring_direction direction,
                                  kindstring_range *out_range);

// 指定位置が真正な単独ASCII文字なら、そのASCII値を返す。
// それ以外の有効な文字位置はKINDSTRING_NOT_FOUNDを返す。
// indexが文字範囲外ならKINDSTRING_OUT_OF_RANGEを返す。
kindstring_status kindstring_ascii_at(const kindstring *string,
                                      size_t index,
                                      uint8_t *out_ascii);

#ifdef __cplusplus
}
#endif

#endif /* KINDSTRING_H */
