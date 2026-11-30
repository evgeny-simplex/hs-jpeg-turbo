{-# LANGUAGE GeneralizedNewtypeDeriving #-}

-- | TurboJPEG API v2.1
--
-- <https://rawcdn.githack.com/libjpeg-turbo/libjpeg-turbo/2.1.x/doc/html/group___turbo_j_p_e_g.html>
module TurboJPEG2 where

import Foreign
import Foreign.C

#include "turbojpeg.h"

-- ** Pixel formats

newtype TJPF = TJPF CInt
  deriving (Eq, Ord, Show, Bits, Storable)

-- | RGB pixel format.
--
-- The red, green, and blue components in the image are stored in 3-byte pixels in the order R, G, B from lowest to highest byte address within each pixel.
pattern TJPF_RGB :: TJPF
pattern TJPF_RGB = TJPF #{const TJPF_RGB}

-- | BGR pixel format.
--
-- The red, green, and blue components in the image are stored in 3-byte pixels in the order B, G, R from lowest to highest byte address within each pixel.
pattern TJPF_BGR :: TJPF
pattern TJPF_BGR = TJPF #{const TJPF_BGR}

-- | RGBX pixel format.
--
-- The red, green, and blue components in the image are stored in 4-byte pixels in the order R, G, B from lowest to highest byte address within each pixel. The X component is ignored when compressing/encoding and undefined when decompressing/decoding.
pattern TJPF_RGBX :: TJPF
pattern TJPF_RGBX = TJPF #{const TJPF_RGBX}

-- | BGRX pixel format.
--
-- The red, green, and blue components in the image are stored in 4-byte pixels in the order B, G, R from lowest to highest byte address within each pixel. The X component is ignored when compressing/encoding and undefined when decompressing/decoding.
pattern TJPF_BGRX :: TJPF
pattern TJPF_BGRX = TJPF #{const TJPF_BGRX}

-- | XBGR pixel format.
--
-- The red, green, and blue components in the image are stored in 4-byte pixels in the order R, G, B from highest to lowest byte address within each pixel. The X component is ignored when compressing/encoding and undefined when decompressing/decoding.
pattern TJPF_XBGR :: TJPF
pattern TJPF_XBGR = TJPF #{const TJPF_XBGR}

-- | XRGB pixel format.
--
-- The red, green, and blue components in the image are stored in 4-byte pixels in the order B, G, R from highest to lowest byte address within each pixel. The X component is ignored when compressing/encoding and undefined when decompressing/decoding.
pattern TJPF_XRGB :: TJPF
pattern TJPF_XRGB = TJPF #{const TJPF_XRGB}

-- | Grayscale pixel format.
--
-- Each 1-byte pixel represents a luminance (brightness) level from 0 to 255.
pattern TJPF_GRAY :: TJPF
pattern TJPF_GRAY = TJPF #{const TJPF_GRAY}

-- | RGBA pixel format.
--
-- This is the same as TJPF_RGBX, except that when decompressing/decoding, the X component is guaranteed to be 0xFF, which can be interpreted as an opaque alpha channel.
pattern TJPF_RGBA :: TJPF
pattern TJPF_RGBA = TJPF #{const TJPF_RGBA}

-- | BGRA pixel format.
--
-- This is the same as TJPF_BGRX, except that when decompressing/decoding, the X component is guaranteed to be 0xFF, which can be interpreted as an opaque alpha channel.
pattern TJPF_BGRA :: TJPF
pattern TJPF_BGRA = TJPF #{const TJPF_BGRA}

-- | ABGR pixel format.
--
-- This is the same as TJPF_XBGR, except that when decompressing/decoding, the X component is guaranteed to be 0xFF, which can be interpreted as an opaque alpha channel.
pattern TJPF_ABGR :: TJPF
pattern TJPF_ABGR = TJPF #{const TJPF_ABGR}

-- | ARGB pixel format.
--
-- This is the same as TJPF_XRGB, except that when decompressing/decoding, the X component is guaranteed to be 0xFF, which can be interpreted as an opaque alpha channel.
pattern TJPF_ARGB :: TJPF
pattern TJPF_ARGB = TJPF #{const TJPF_ARGB}

-- | CMYK pixel format.
--
-- Unlike RGB, which is an additive color model used primarily for display, CMYK (Cyan/Magenta/Yellow/Key) is a subtractive color model used primarily for printing. In the CMYK color model, the value of each color component typically corresponds to an amount of cyan, magenta, yellow, or black ink that is applied to a white background. In order to convert between CMYK and RGB, it is necessary to use a color management system (CMS.) A CMS will attempt to map colors within the printer's gamut to perceptually similar colors in the display's gamut and vice versa, but the mapping is typically not 1:1 or reversible, nor can it be defined with a simple formula. Thus, such a conversion is out of scope for a codec library. However, the TurboJPEG API allows for compressing packed-pixel CMYK images into YCCK JPEG images (see TJCS_YCCK) and decompressing YCCK JPEG images into packed-pixel CMYK images.
pattern TJPF_CMYK :: TJPF
pattern TJPF_CMYK = TJPF #{const TJPF_CMYK}

-- | Unknown pixel format.
--
-- Currently this is only used by tjLoadImage().
pattern TJPF_UNKNOWN :: TJPF
pattern TJPF_UNKNOWN = TJPF (#{const TJPF_UNKNOWN})

tjpfNames :: [(TJPF, String)]
tjpfNames =
  [ (TJPF_RGB, "TJPF_RGB")
  , (TJPF_BGR, "TJPF_BGR")
  , (TJPF_RGBX, "TJPF_RGBX")
  , (TJPF_BGRX, "TJPF_BGRX")
  , (TJPF_XBGR, "TJPF_XBGR")
  , (TJPF_XRGB, "TJPF_XRGB")
  , (TJPF_GRAY, "TJPF_GRAY")
  , (TJPF_RGBA, "TJPF_RGBA")
  , (TJPF_BGRA, "TJPF_BGRA")
  , (TJPF_ABGR, "TJPF_ABGR")
  , (TJPF_ARGB, "TJPF_ARGB")
  , (TJPF_CMYK, "TJPF_CMYK")
  , (TJPF_UNKNOWN, "TJPF_UNKNOWN")
  ]

tjPixelSize :: TJPF -> Maybe CInt
tjPixelSize = \case
  -- TJPF_RGB -> Just #{const tjPixelSize[TJPF_RGB]} -- BUG: some CCs throw "variable length array declaration cannot have 'static' storage duration"
  TJPF_RGB -> Just 3
  TJPF_BGR -> Just 3
  TJPF_RGBX -> Just 4
  TJPF_BGRX -> Just 4
  TJPF_XBGR -> Just 4
  TJPF_XRGB -> Just 4
  TJPF_GRAY -> Just 1
  TJPF_RGBA -> Just 4
  TJPF_BGRA -> Just 4
  TJPF_ABGR -> Just 4
  TJPF_ARGB -> Just 4
  TJPF_CMYK -> Just 4
  _ -> Nothing
