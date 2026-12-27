#include "kindstring.h"

#include <grapheme.h>
#include <stdlib.h>
#include <string.h>

// 1バイトのASCII文字として表現できない書記素クラスタの代替値。
#define SKELETON_OTHER UINT8_C(0xFF)

struct kindstring {
    uint8_t *utf8;
    uint32_t *offsets;
    uint8_t *skeleton;
    size_t byteCount;
    size_t characterCount;
    size_t utf8Capacity;
    size_t offsetCapacity;
    size_t skeletonCapacity;
};

// UTF-8データの形式とサイズを検証する。
// SIZE_MAXはlibgraphemeでNUL終端文字列として扱われるため使用しない。
static kindstring_status validateUtf8(kindstring_utf8 input)
{
    if (input.data == NULL && input.byte_count != 0) {
        return KINDSTRING_INVALID_ARGUMENT;
    }
    if (input.byte_count > UINT32_MAX || input.byte_count == SIZE_MAX) {
        return KINDSTRING_OVERFLOW;
    }

    size_t offset = 0;
    while (offset < input.byte_count) {
        // ASCIIは常に1バイトの正規のUTF-8表現となる。
        if (input.data[offset] <= UINT8_C(0x7F)) {
            ++offset;
            continue;
        }

        size_t remaining = input.byte_count - offset;
        uint_least32_t codepoint;
        size_t length = grapheme_decode_utf8(
            (const char *)(input.data + offset), remaining, &codepoint);

        if (length == 0 || length > remaining) {
            return KINDSTRING_INVALID_UTF8;
        }

        // libgraphemeは不正な入力にもU+FFFDを返す。
        // 正規のUTF-8で表現されたU+FFFDのみを許容する。
        if (codepoint == GRAPHEME_INVALID_CODEPOINT &&
            !(length == 3 &&
              input.data[offset] == UINT8_C(0xEF) &&
              input.data[offset + 1] == UINT8_C(0xBF) &&
              input.data[offset + 2] == UINT8_C(0xBD))) {
            return KINDSTRING_INVALID_UTF8;
        }
        offset += length;
    }
    return KINDSTRING_OK;
}

// 検証済みUTF-8の書記素境界から、次の書記素クラスタの長さを取得する。
// UAX #29 (Unicode 17.0.0)ではASCII同士はCRLF以外で結合しない。
// 次のコードポイントが非ASCIIの場合は結合文字等の可能性があるため委ねる。
static size_t nextCharacterLength(const uint8_t *data, size_t remaining)
{
    if (data[0] <= UINT8_C(0x7F)) {
        if (remaining == 1) {
            return 1;
        }
        if (data[1] <= UINT8_C(0x7F)) {
            return data[0] == '\r' && data[1] == '\n' ? 2 : 1;
        }
    }
    return grapheme_next_character_break_utf8((const char *)data, remaining);
}

// 検証済みUTF-8の書記素クラスタ数を数える。
static kindstring_status countCharacters(kindstring_utf8 input,
                                         size_t *outCount)
{
    size_t offset = 0;
    size_t count = 0;

    while (offset < input.byte_count) {
        size_t remaining = input.byte_count - offset;
        size_t length = nextCharacterLength(input.data + offset, remaining);
        if (length == 0 || length > remaining) {
            return KINDSTRING_INVALID_UTF8;
        }
        offset += length;
        ++count;
    }

    *outCount = count;
    return KINDSTRING_OK;
}

// オフセットの表現範囲とlibgraphemeの長さ指定から最大バイト数を決める。
static size_t maximumByteCount(void)
{
    return SIZE_MAX > UINT32_MAX ? (size_t)UINT32_MAX : SIZE_MAX - 1;
}

// 構造体とUTF-8配列の必要量を確保する。
static kindstring_status allocateUtf8Storage(size_t byteCount, kindstring **out)
{
    if (byteCount > maximumByteCount()) {
        return KINDSTRING_OVERFLOW;
    }

    kindstring *string = malloc(sizeof(*string));
    if (string == NULL) {
        return KINDSTRING_NO_MEMORY;
    }
    *string = (kindstring){0};

    if (byteCount != 0) {
        string->utf8 = malloc(byteCount);
        if (string->utf8 == NULL) {
            kindstring_destroy(string);
            return KINDSTRING_NO_MEMORY;
        }
    }
    string->byteCount = byteCount;
    string->utf8Capacity = byteCount;

    *out = string;
    return KINDSTRING_OK;
}

// 新規ハンドルのオフセット配列とSkeletonを確保する。
// 空文字列でもoffsets[0]を確保し、失敗時は呼び出し側でハンドルを破棄する。
static kindstring_status allocateIndexes(kindstring *string, size_t characterCount)
{
    if (characterCount > string->byteCount ||
        characterCount >= SIZE_MAX / sizeof(uint32_t)) {
        return KINDSTRING_OVERFLOW;
    }

    size_t offsetCount = characterCount + 1;
    string->offsets = malloc(offsetCount * sizeof(*string->offsets));
    if (string->offsets == NULL) {
        return KINDSTRING_NO_MEMORY;
    }

    if (characterCount != 0) {
        string->skeleton = malloc(characterCount);
        if (string->skeleton == NULL) {
            return KINDSTRING_NO_MEMORY;
        }
    }

    string->characterCount = characterCount;
    string->offsetCapacity = offsetCount;
    string->skeletonCapacity = characterCount;
    string->offsets[characterCount] = (uint32_t)string->byteCount;
    return KINDSTRING_OK;
}

// 生成・複製に必要な3配列の容量を確保する。
static kindstring_status allocateStorage(size_t byteCount,
                                         size_t characterCount,
                                         kindstring **out)
{
    if (characterCount > byteCount ||
        characterCount >= SIZE_MAX / sizeof(uint32_t)) {
        return KINDSTRING_OVERFLOW;
    }

    kindstring *string;
    kindstring_status status = allocateUtf8Storage(byteCount, &string);
    if (status != KINDSTRING_OK) {
        return status;
    }
    status = allocateIndexes(string, characterCount);
    if (status != KINDSTRING_OK) {
        kindstring_destroy(string);
        return status;
    }

    *out = string;
    return KINDSTRING_OK;
}

// 確保済みの配列に書記素クラスタの開始位置とSkeletonを格納する。
static kindstring_status buildIndexes(kindstring *string)
{
    size_t offset = 0;
    size_t index = 0;

    while (offset < string->byteCount) {
        if (index >= string->characterCount) {
            return KINDSTRING_INVALID_UTF8;
        }

        size_t remaining = string->byteCount - offset;
        size_t length = nextCharacterLength(string->utf8 + offset, remaining);
        if (length == 0 || length > remaining) {
            return KINDSTRING_INVALID_UTF8;
        }

        string->offsets[index] = (uint32_t)offset;
        string->skeleton[index] =
            length == 1 && string->utf8[offset] <= UINT8_C(0x7F)
            ? string->utf8[offset]
            : SKELETON_OTHER;

        offset += length;
        ++index;
    }

    if (index != string->characterCount) {
        return KINDSTRING_INVALID_UTF8;
    }
    string->offsets[index] = (uint32_t)offset;

    return KINDSTRING_OK;
}

// 文字インデックスの半開区間を検証する。
static kindstring_status validateRange(const kindstring *string,
                                       kindstring_range range)
{
    if (string == NULL) {
        return KINDSTRING_INVALID_ARGUMENT;
    }
    if (range.start > range.end || range.end > string->characterCount) {
        return KINDSTRING_OUT_OF_RANGE;
    }
    return KINDSTRING_OK;
}


/* 生成・破棄 */

kindstring_status kindstring_create(kindstring_utf8 input, kindstring **out)
{
    if (out == NULL) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring_status status = validateUtf8(input);
    if (status != KINDSTRING_OK) {
        return status;
    }

    size_t characterCount;
    status = countCharacters(input, &characterCount);
    if (status != KINDSTRING_OK) {
        return status;
    }

    kindstring *string;
    status = allocateStorage(input.byte_count, characterCount, &string);
    if (status != KINDSTRING_OK) {
        return status;
    }

    if (input.byte_count != 0) {
        memcpy(string->utf8, input.data, input.byte_count);
    }

    status = buildIndexes(string);
    if (status != KINDSTRING_OK) {
        kindstring_destroy(string);
        return status;
    }

    *out = string;
    return KINDSTRING_OK;
}

void kindstring_destroy(kindstring *string)
{
    if (string == NULL) {
        return;
    }

    free(string->utf8);
    free(string->offsets);
    free(string->skeleton);
    free(string);
}

kindstring_status kindstring_clone(const kindstring *string, kindstring **out)
{
    if (string == NULL || out == NULL) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring *clone;
    kindstring_status status = allocateStorage(
        string->byteCount, string->characterCount, &clone);
    if (status != KINDSTRING_OK) {
        return status;
    }

    if (string->byteCount != 0) {
        memcpy(clone->utf8, string->utf8, string->byteCount);
    }
    memcpy(clone->offsets, string->offsets,
           (string->characterCount + 1) * sizeof(*string->offsets));

    if (string->characterCount != 0) {
        memcpy(clone->skeleton, string->skeleton, string->characterCount);
    }

    *out = clone;
    return KINDSTRING_OK;
}


/* 情報取得 */

size_t kindstring_count(const kindstring *string)
{
    return string->characterCount;
}

size_t kindstring_byte_count(const kindstring *string)
{
    return string->byteCount;
}

kindstring_status kindstring_range_byte_count(const kindstring *string,
                                              kindstring_range range,
                                              size_t *out_byte_count)
{
    if (out_byte_count == NULL) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring_status status = validateRange(string, range);
    if (status != KINDSTRING_OK) {
        return status;
    }

    *out_byte_count = (size_t)string->offsets[range.end]
                    - (size_t)string->offsets[range.start];
    return KINDSTRING_OK;
}


/* データ取得 */

// 検証済み範囲のUTF-8データを指す内部参照を作る。
// 空範囲ではNULLを返し、空配列に対するポインタ演算を避ける。
static kindstring_utf8 rangeUtf8(const kindstring *string,
                                kindstring_range range)
{
    size_t start = string->offsets[range.start];
    size_t end = string->offsets[range.end];
    return (kindstring_utf8){
        start == end ? NULL : string->utf8 + start,
        end - start
    };
}

kindstring_status kindstring_copy_utf8(const kindstring *string,
                                       kindstring_range range,
                                       kindstring_utf8_buffer *buffer)
{
    if (buffer == NULL || (buffer->data == NULL && buffer->capacity != 0)) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring_status status = validateRange(string, range);
    if (status != KINDSTRING_OK) {
        return status;
    }

    kindstring_utf8 input = rangeUtf8(string, range);
    if (input.byte_count > buffer->capacity) {
        return KINDSTRING_BUFFER_TOO_SMALL;
    }

    if (input.byte_count != 0) {
        memcpy(buffer->data, input.data, input.byte_count);
    }
    buffer->byte_count = input.byte_count;

    return KINDSTRING_OK;
}


/* 検索・比較 */

// 検証済みUTF-8データを符号なしバイト列として比較する。
// 共通する長さの部分が等しい場合は、バイト数によって順序を決める。
static int compareUtf8(kindstring_utf8 left, kindstring_utf8 right)
{
    size_t commonLength = left.byte_count < right.byte_count
                        ? left.byte_count : right.byte_count;

    if (commonLength != 0) {
        int order = memcmp(left.data, right.data, commonLength);
        if (order != 0) {
            return order < 0 ? -1 : 1;
        }
    }

    if (left.byte_count < right.byte_count) {
        return -1;
    }
    if (left.byte_count > right.byte_count) {
        return 1;
    }
    return 0;
}

// indexを始点としてneedleに一致し、終点も書記素境界となるか確認する。
// indexとneedleのバイト範囲が有効であることは呼び出し側で保証する。
static bool matchAt(const kindstring *string, size_t index,
                    size_t rangeEnd, kindstring_utf8 needle,
                    kindstring_range *outRange)
{
    size_t startByte = string->offsets[index];
    // 多くの候補を1バイトの比較だけで除外する。
    if (string->utf8[startByte] != needle.data[0]) {
        return false;
    }
    if (needle.byte_count > 1 &&
        memcmp(string->utf8 + startByte, needle.data, needle.byte_count) != 0) {
        return false;
    }

    // 純粋なバイト列として一致する場合のみ終点の書記素境界を二分探索する。
    size_t endByte = startByte + needle.byte_count;
    size_t lower = index + 1;
    size_t upper = rangeEnd;
    while (lower < upper) {
        size_t middle = lower + (upper - lower) / 2;
        if (string->offsets[middle] < endByte) {
            lower = middle + 1;
        } else {
            upper = middle;
        }
    }

    if (string->offsets[lower] != endByte) {
        return false;
    }

    *outRange = (kindstring_range){index, lower};
    return true;
}

kindstring_status kindstring_find(const kindstring *string,
                                  kindstring_range range,
                                  kindstring_utf8 needle,
                                  kindstring_direction direction,
                                  kindstring_range *out_range)
{
    if (out_range == NULL || needle.byte_count == 0 ||
        (direction != KINDSTRING_FORWARD && direction != KINDSTRING_BACKWARD)) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring_status status = validateRange(string, range);
    if (status != KINDSTRING_OK) {
        return status;
    }
    status = validateUtf8(needle);
    if (status != KINDSTRING_OK) {
        return status;
    }

    size_t startByte = string->offsets[range.start];
    size_t endByte = string->offsets[range.end];
    if (needle.byte_count > endByte - startByte) {
        return KINDSTRING_NOT_FOUND;
    }
    size_t lastStartByte = endByte - needle.byte_count;

    if (direction == KINDSTRING_FORWARD) {
        for (size_t i = range.start; i < range.end; ++i) {
            if (string->offsets[i] > lastStartByte) {
                break;
            }
            if (matchAt(string, i, range.end, needle, out_range)) {
                return KINDSTRING_OK;
            }
        }
    } else {
        for (size_t i = range.end; i > range.start;) {
            --i;
            if (string->offsets[i] > lastStartByte) {
                continue;
            }
            if (matchAt(string, i, range.end, needle, out_range)) {
                return KINDSTRING_OK;
            }
        }
    }

    return KINDSTRING_NOT_FOUND;
}

kindstring_status kindstring_compare(const kindstring *string,
                                     kindstring_range range,
                                     kindstring_utf8 other,
                                     int *out_order)
{
    if (out_order == NULL) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring_status status = validateRange(string, range);
    if (status != KINDSTRING_OK) {
        return status;
    }
    status = validateUtf8(other);
    if (status != KINDSTRING_OK) {
        return status;
    }

    *out_order = compareUtf8(rangeUtf8(string, range), other);
    return KINDSTRING_OK;
}

kindstring_status kindstring_compare_ranges(const kindstring *left,
                                            kindstring_range left_range,
                                            const kindstring *right,
                                            kindstring_range right_range,
                                            int *out_order)
{
    if (out_order == NULL) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring_status status = validateRange(left, left_range);
    if (status != KINDSTRING_OK) {
        return status;
    }
    status = validateRange(right, right_range);
    if (status != KINDSTRING_OK) {
        return status;
    }

    *out_order = compareUtf8(rangeUtf8(left, left_range),
                             rangeUtf8(right, right_range));
    return KINDSTRING_OK;
}


/* 字句走査 */

// ASCII文字の集合を判定用の配列に変換する。
// setは呼び出し側で初期化しておく。
static kindstring_status makeAsciiSet(kindstring_utf8 input, bool set[128])
{
    if (input.data == NULL && input.byte_count != 0) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    for (size_t i = 0; i < input.byte_count; ++i) {
        uint8_t ascii = input.data[i];
        if (ascii > UINT8_C(0x7F)) {
            return KINDSTRING_INVALID_ARGUMENT;
        }
        set[ascii] = true;
    }

    return KINDSTRING_OK;
}

// 指定位置の書記素クラスタを読み飛ばせるか判定する。
static bool canSkip(const kindstring *string, size_t index,
                    const bool allowed[128], bool includeNonAscii)
{
    uint8_t ascii = string->skeleton[index];
    if (ascii <= UINT8_C(0x7F)) {
        return allowed[ascii];
    }

    if (!includeNonAscii) {
        return false;
    }

    // CRLFもSkeleton上では代替値となるため、実データを確認する。
    // ASCII文字と結合文字で構成された書記素クラスタも許容する。
    size_t start = string->offsets[index];
    size_t end = string->offsets[index + 1];
    for (size_t i = start; i < end; ++i) {
        if (string->utf8[i] > UINT8_C(0x7F)) {
            return true;
        }
    }

    return false;
}

kindstring_status kindstring_scan(const kindstring *string,
                                  kindstring_range range,
                                  kindstring_utf8 targets,
                                  int escape,
                                  kindstring_scan_result *out)
{
    if (out == NULL ||
        (escape != KINDSTRING_NO_ESCAPE && (escape < 0 || escape > 0x7F))) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring_status status = validateRange(string, range);
    if (status != KINDSTRING_OK) {
        return status;
    }

    bool targetSet[128] = {false};
    status = makeAsciiSet(targets, targetSet);
    if (status != KINDSTRING_OK) {
        return status;
    }

    for (size_t i = range.start; i < range.end; ++i) {
        uint8_t ascii = string->skeleton[i];
        if (ascii > UINT8_C(0x7F)) {
            continue;
        }

        // エスケープ文字自身と、直後の1書記素クラスタを除外する。
        if ((int)ascii == escape) {
            if (i + 1 < range.end) {
                ++i;
            }
            continue;
        }

        if (targetSet[ascii]) {
            *out = (kindstring_scan_result){i, ascii};
            return KINDSTRING_OK;
        }
    }

    return KINDSTRING_NOT_FOUND;
}

kindstring_status kindstring_skip(const kindstring *string,
                                  kindstring_range range,
                                  kindstring_utf8 allowed,
                                  bool include_non_ascii,
                                  kindstring_direction direction,
                                  kindstring_range *out_range)
{
    if (out_range == NULL ||
        (direction != KINDSTRING_FORWARD && direction != KINDSTRING_BACKWARD)) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    kindstring_status status = validateRange(string, range);
    if (status != KINDSTRING_OK) {
        return status;
    }

    bool allowedSet[128] = {false};
    status = makeAsciiSet(allowed, allowedSet);
    if (status != KINDSTRING_OK) {
        return status;
    }

    if (direction == KINDSTRING_FORWARD) {
        size_t end = range.start;
        while (end < range.end &&
               canSkip(string, end, allowedSet, include_non_ascii)) {
            ++end;
        }
        *out_range = (kindstring_range){range.start, end};
    } else {
        size_t start = range.end;
        while (start > range.start &&
               canSkip(string, start - 1, allowedSet, include_non_ascii)) {
            --start;
        }
        *out_range = (kindstring_range){start, range.end};
    }

    return KINDSTRING_OK;
}

kindstring_status kindstring_ascii_at(const kindstring *string,
                                      size_t index,
                                      uint8_t *out_ascii)
{
    if (string == NULL || out_ascii == NULL) {
        return KINDSTRING_INVALID_ARGUMENT;
    }
    if (index >= string->characterCount) {
        return KINDSTRING_OUT_OF_RANGE;
    }

    uint8_t ascii = string->skeleton[index];
    if (ascii > UINT8_C(0x7F)) {
        return KINDSTRING_NOT_FOUND;
    }

    *out_ascii = ascii;
    return KINDSTRING_OK;
}


/* 容量管理 */

// 拡張時は必要量に25%の余裕を加える。最低256要素。
static size_t grownCapacity(size_t current, size_t required, size_t maximum)
{
    if (required <= current) {
        return current;
    }

    size_t extra = required / 4;
    if (extra < 256) {
        extra = 256;
    }
    if (extra > maximum - required) {
        return maximum;
    }
    return required + extra;
}

// 0要素への縮小はfreeで処理し、reallocの実装依存動作を避ける。
static kindstring_status resizeArray(void *data, size_t count,
                                     size_t elementSize, void **out)
{
    if (count == 0) {
        free(data);
        *out = NULL;
        return KINDSTRING_OK;
    }

    if (count > SIZE_MAX / elementSize) {
        return KINDSTRING_OVERFLOW;
    }

    void *allocation = realloc(data, count * elementSize);
    if (allocation == NULL) {
        return KINDSTRING_NO_MEMORY;
    }

    *out = allocation;
    return KINDSTRING_OK;
}

// 3配列の容量を変更する。確保に失敗しても文字列の内容は維持する。
// 指定容量は現在の内容を格納できることを呼び出し側で保証する。
static kindstring_status resizeStorage(kindstring *string,
                                       size_t utf8Capacity,
                                       size_t offsetCapacity,
                                       size_t skeletonCapacity)
{
    void *allocation;
    kindstring_status status;

    if (utf8Capacity != string->utf8Capacity) {
        status = resizeArray(string->utf8, utf8Capacity,
                             sizeof(*string->utf8), &allocation);
        if (status != KINDSTRING_OK) {
            return status;
        }
        string->utf8 = allocation;
        string->utf8Capacity = utf8Capacity;
    }

    if (offsetCapacity != string->offsetCapacity) {
        status = resizeArray(string->offsets, offsetCapacity,
                             sizeof(*string->offsets), &allocation);
        if (status != KINDSTRING_OK) {
            return status;
        }
        string->offsets = allocation;
        string->offsetCapacity = offsetCapacity;
    }

    if (skeletonCapacity != string->skeletonCapacity) {
        status = resizeArray(string->skeleton, skeletonCapacity,
                             sizeof(*string->skeleton), &allocation);
        if (status != KINDSTRING_OK) {
            return status;
        }
        string->skeleton = allocation;
        string->skeletonCapacity = skeletonCapacity;
    }

    return KINDSTRING_OK;
}

// 更新後の内容を格納する容量を確保する。自動縮小は行わない。
static kindstring_status reserveStorage(kindstring *string,
                                        size_t byteCount,
                                        size_t characterCount)
{
    size_t maxBytes = maximumByteCount();
    size_t maxOffsets = SIZE_MAX / sizeof(*string->offsets);
    if (maxBytes < maxOffsets) {
        maxOffsets = maxBytes + 1;
    }

    if (byteCount > maxBytes || characterCount > byteCount ||
        characterCount >= maxOffsets) {
        return KINDSTRING_OVERFLOW;
    }

    return resizeStorage(
        string,
        grownCapacity(string->utf8Capacity, byteCount, maxBytes),
        grownCapacity(string->offsetCapacity, characterCount + 1, maxOffsets),
        grownCapacity(string->skeletonCapacity, characterCount, maxBytes));
}

kindstring_status kindstring_shrink_to_fit(kindstring *string)
{
    if (string == NULL) {
        return KINDSTRING_INVALID_ARGUMENT;
    }

    return resizeStorage(string, string->byteCount, string->characterCount + 1,
                         string->characterCount);
}


/* 編集 */

// 単独ASCIIまたはCRLFを再解析範囲の基準として利用する。
// UAX #29 (Unicode 17.0.0)の文脈依存の結合規則はこれらを越えて伝播しない。
// 単独ASCIIとそれ以外の分類は、編集前に確定したSkeletonを参照する。
static bool isEditAnchor(const kindstring *string, size_t index)
{
    if (string->skeleton[index] <= UINT8_C(0x7F)) {
        return true;
    }

    // CRLFは代替値で表現されるが、改行も再解析の基準にできる。
    uint8_t first = string->utf8[string->offsets[index]];
    return first == '\r' || first == '\n';
}

// 置換範囲の前後にある最寄りの基準文字を再解析範囲に含める。
// 基準文字自身と置換データの結合（結合文字、CRLF等）も判定し直す。
// 基準文字が見つからなければ従来通り文字列の端までを対象とする。
static kindstring_range editWindowRange(const kindstring *string,
                                        kindstring_range range)
{
    size_t start = range.start;
    while (start > 0) {
        --start;
        if (isEditAnchor(string, start)) {
            break;
        }
    }

    size_t end = range.end;
    while (end < string->characterCount) {
        bool anchor = isEditAnchor(string, end);
        ++end;
        if (anchor) {
            break;
        }
    }

    return (kindstring_range){start, end};
}

// 再解析範囲の編集後データを一時ハンドルとして生成する。
// UTF-8の検証と編集後全文の長さの検証は呼び出し側で済ませておく。
static kindstring_status makeEditWindow(const kindstring *string,
                                       kindstring_range range,
                                       kindstring_range windowRange,
                                       kindstring_utf8 replacement,
                                       kindstring **out)
{
    size_t windowStart = string->offsets[windowRange.start];
    size_t windowEnd = string->offsets[windowRange.end];
    size_t editStart = string->offsets[range.start];
    size_t editEnd = string->offsets[range.end];
    size_t prefixBytes = editStart - windowStart;
    size_t suffixBytes = windowEnd - editEnd;
    size_t byteCount = prefixBytes + replacement.byte_count + suffixBytes;

    kindstring *window;
    kindstring_status status = allocateUtf8Storage(byteCount, &window);
    if (status != KINDSTRING_OK) {
        return status;
    }

    if (prefixBytes != 0) {
        memcpy(window->utf8, string->utf8 + windowStart, prefixBytes);
    }
    if (replacement.byte_count != 0) {
        memcpy(window->utf8 + prefixBytes, replacement.data, replacement.byte_count);
    }
    if (suffixBytes != 0) {
        memcpy(window->utf8 + prefixBytes + replacement.byte_count,
               string->utf8 + editEnd, suffixBytes);
    }

    size_t characterCount;
    status = countCharacters((kindstring_utf8){window->utf8, window->byteCount},
                             &characterCount);
    if (status == KINDSTRING_OK) {
        status = allocateIndexes(window, characterCount);
    }
    if (status == KINDSTRING_OK) {
        status = buildIndexes(window);
    }
    if (status != KINDSTRING_OK) {
        kindstring_destroy(window);
        return status;
    }

    *out = window;
    return KINDSTRING_OK;
}

// 再解析した範囲のうち、元の書記素境界と一致する前後の文字を除外する。
// 編集指定範囲の外側だけを調べるので、対応するUTF-8データは等しい。
static void affectedRanges(const kindstring *string, const kindstring *window,
                           kindstring_range range, kindstring_range windowRange,
                           kindstring_range *oldRange, kindstring_range *localNewRange)
{
    size_t windowStart = string->offsets[windowRange.start];
    size_t windowEnd = string->offsets[windowRange.end];

    size_t prefix = 0;
    while (prefix < range.start - windowRange.start &&
           prefix < window->characterCount) {
        size_t oldEnd = (size_t)string->offsets[windowRange.start + prefix + 1]
                      - windowStart;
        if (oldEnd != window->offsets[prefix + 1]) {
            break;
        }
        ++prefix;
    }

    size_t suffix = 0;
    while (suffix < windowRange.end - range.end &&
           suffix < window->characterCount - prefix) {
        size_t oldStart = windowEnd
                        - (size_t)string->offsets[windowRange.end - suffix - 1];
        size_t newStart = window->byteCount
                        - (size_t)window->offsets[window->characterCount - suffix - 1];
        if (oldStart != newStart) {
            break;
        }
        ++suffix;
    }

    *oldRange = (kindstring_range){
        windowRange.start + prefix, windowRange.end - suffix
    };
    *localNewRange = (kindstring_range){
        prefix, window->characterCount - suffix
    };
}

// 確保済み領域に実際の変更範囲だけを反映する。ここから先は確保を行わない。
// 変更されない後続のデータ、Skeleton、オフセットを移動し、オフセットを補正する。
static void applyEdit(kindstring *string, kindstring_range oldRange,
                      const kindstring *window, kindstring_range localNewRange)
{
    size_t oldStartByte = string->offsets[oldRange.start];
    size_t oldEndByte = string->offsets[oldRange.end];
    size_t localStartByte = window->offsets[localNewRange.start];
    size_t localEndByte = window->offsets[localNewRange.end];
    size_t newBytes = localEndByte - localStartByte;
    size_t newCharacters = localNewRange.end - localNewRange.start;
    size_t newEndByte = oldStartByte + newBytes;
    size_t newEndIndex = oldRange.start + newCharacters;
    size_t suffixBytes = string->byteCount - oldEndByte;
    size_t suffixCharacters = string->characterCount - oldRange.end;
    size_t newByteCount = newEndByte + suffixBytes;
    size_t newCharacterCount = newEndIndex + suffixCharacters;

    if (suffixBytes != 0 && newEndByte != oldEndByte) {
        memmove(string->utf8 + newEndByte, string->utf8 + oldEndByte, suffixBytes);
    }
    if (newBytes != 0) {
        memcpy(string->utf8 + oldStartByte, window->utf8 + localStartByte, newBytes);
    }

    if (suffixCharacters != 0 && newEndIndex != oldRange.end) {
        memmove(string->skeleton + newEndIndex, string->skeleton + oldRange.end,
                suffixCharacters * sizeof(*string->skeleton));
    }
    if (newCharacters != 0) {
        memcpy(string->skeleton + oldRange.start,
               window->skeleton + localNewRange.start,
               newCharacters * sizeof(*string->skeleton));
    }

    // 末尾オフセットを含めて後続部分の位置を合わせる。
    if (newEndIndex != oldRange.end) {
        memmove(string->offsets + newEndIndex, string->offsets + oldRange.end,
                (suffixCharacters + 1) * sizeof(*string->offsets));
    }
    if (newEndByte != oldEndByte) {
        for (size_t i = newEndIndex; i <= newCharacterCount; ++i) {
            string->offsets[i] = (uint32_t)(
                (size_t)string->offsets[i] - oldEndByte + newEndByte);
        }
    }
    for (size_t i = 0; i < newCharacters; ++i) {
        string->offsets[oldRange.start + i] = (uint32_t)(
            oldStartByte + ((size_t)window->offsets[localNewRange.start + i]
                            - localStartByte));
    }

    string->byteCount = newByteCount;
    string->characterCount = newCharacterCount;
}

kindstring_status kindstring_replace(kindstring *string,
                                     kindstring_range range,
                                     kindstring_utf8 replacement,
                                     kindstring_edit_result *result)
{
    kindstring_status status = validateRange(string, range);
    if (status != KINDSTRING_OK) {
        return status;
    }
    status = validateUtf8(replacement);
    if (status != KINDSTRING_OK) {
        return status;
    }

    size_t removedBytes = (size_t)string->offsets[range.end]
                        - (size_t)string->offsets[range.start];
    size_t retainedBytes = string->byteCount - removedBytes;
    if (replacement.byte_count > maximumByteCount() - retainedBytes) {
        return KINDSTRING_OVERFLOW;
    }
    size_t newByteCount = retainedBytes + replacement.byte_count;

    // 何も置換しない場合は一時領域の確保も必要ない。
    if (range.start == range.end && replacement.byte_count == 0) {
        if (result != NULL) {
            *result = (kindstring_edit_result){range, range, {NULL, 0}};
        }
        return KINDSTRING_OK;
    }

    kindstring_range windowRange = editWindowRange(string, range);
    kindstring *window;
    status = makeEditWindow(string, range, windowRange, replacement, &window);
    if (status != KINDSTRING_OK) {
        return status;
    }

    kindstring_range oldRange;
    kindstring_range localNewRange;
    affectedRanges(string, window, range, windowRange, &oldRange, &localNewRange);
    size_t newCharacters = localNewRange.end - localNewRange.start;
    size_t newCharacterCount = string->characterCount
                             - (oldRange.end - oldRange.start) + newCharacters;
    kindstring_range newRange = {oldRange.start, oldRange.start + newCharacters};

    // Undoに必要な旧データは、要求があった場合のみ確保する。
    uint8_t *oldData = NULL;
    size_t oldByteCount = 0;
    if (result != NULL) {
        kindstring_utf8 oldUtf8 = rangeUtf8(string, oldRange);
        oldByteCount = oldUtf8.byte_count;
        if (oldByteCount != 0) {
            oldData = malloc(oldByteCount);
            if (oldData == NULL) {
                kindstring_destroy(window);
                return KINDSTRING_NO_MEMORY;
            }
            memcpy(oldData, oldUtf8.data, oldByteCount);
        }
    }

    // すべての確保が成功するまでは3配列の論理的な内容を変更しない。
    status = reserveStorage(string, newByteCount, newCharacterCount);
    if (status != KINDSTRING_OK) {
        free(oldData);
        kindstring_destroy(window);
        return status;
    }

    applyEdit(string, oldRange, window, localNewRange);
    kindstring_destroy(window);

    if (result != NULL) {
        *result = (kindstring_edit_result){
            oldRange, newRange, {oldData, oldByteCount}
        };
    }

    return KINDSTRING_OK;
}

void kindstring_edit_result_dispose(kindstring_edit_result *result)
{
    if (result != NULL) {
        free((void *)result->old_utf8.data);
        result->old_utf8 = (kindstring_utf8){NULL, 0};
    }
}
