module Codec.Picture.Spng
  ( EncodeOptions(..)
  , encodePng
  ) where

import Codec.Picture (Image(..), PixelRGBA8)
import Control.Exception (bracket, mask_)
import Control.Monad (forM_, unless)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe qualified as BU
import Data.Vector.Storable qualified as V
import Data.Word (Word32, Word8)
import Foreign (Ptr, alloca, allocaBytes, castPtr, fillBytes, nullPtr, peek, plusPtr, pokeArray, pokeByteOff)
import Foreign.C.String (CString, peekCString)
import Foreign.C.Types (CInt(..), CSize(..))

#include "spng.h"

data EncodeOptions = EncodeOptions
  { compressionLevel :: Int
  , filtering :: Bool
  , iccProfile :: Maybe ByteString
  }
  deriving (Eq, Show)

encodePng :: EncodeOptions -> Image PixelRGBA8 -> IO (Either String ByteString)
encodePng EncodeOptions{compressionLevel, filtering, iccProfile} Image{imageWidth, imageHeight, imageData}
  | compressionLevel < 0 || compressionLevel > 9 = pure $ Left "invalid encode options"
  | otherwise = withProfile \profile -> bracket (spngCtxNew #{const SPNG_CTX_ENCODER}) spngCtxFree \ctx -> runExceptT do
      check $ spngSetOption ctx #{const SPNG_ENCODE_TO_BUFFER} 1
      check $ spngSetOption ctx #{const SPNG_IMG_COMPRESSION_LEVEL} (fromIntegral compressionLevel)
      unless filtering $ check $ spngSetOption ctx #{const SPNG_FILTER_CHOICE} #{const SPNG_DISABLE_FILTERING}
      check $ allocaBytes #{size struct spng_ihdr} \ihdr -> do
        fillBytes ihdr 0 #{size struct spng_ihdr}
        #{poke struct spng_ihdr, width} ihdr (fromIntegral @Int @Word32 imageWidth)
        #{poke struct spng_ihdr, height} ihdr (fromIntegral @Int @Word32 imageHeight)
        #{poke struct spng_ihdr, bit_depth} ihdr (8 :: Word8)
        #{poke struct spng_ihdr, color_type} ihdr (#{const SPNG_COLOR_TYPE_TRUECOLOR_ALPHA} :: Word8)
        spngSetIhdr ctx ihdr
      forM_ profile \(buf, len) -> check $ allocaBytes #{size struct spng_iccp} \iccp -> do
        fillBytes iccp 0 #{size struct spng_iccp}
        pokeArray (#{ptr struct spng_iccp, profile_name} iccp) (B.unpack "ICC Profile")
        #{poke struct spng_iccp, profile_len} iccp (fromIntegral @Int @CSize len)
        #{poke struct spng_iccp, profile} iccp buf
        spngSetIccp ctx iccp
      check $ V.unsafeWith imageData \pixels ->
        spngEncodeImage ctx (castPtr pixels) (fromIntegral $ V.length imageData) #{const SPNG_FMT_PNG} #{const SPNG_ENCODE_FINALIZE}
      ExceptT $ alloca \lenPtr -> alloca \errPtr -> mask_ do
        png <- spngGetPngBuffer ctx lenPtr errPtr
        if png == nullPtr
          then Left <$> (peek errPtr >>= spngStrerror >>= peekCString)
          else Right <$> (peek lenPtr >>= \len -> BU.unsafePackMallocCStringLen (castPtr png, fromIntegral len))
  where
    withProfile action = maybe (action Nothing) (\p -> BU.unsafeUseAsCStringLen p (action . Just)) iccProfile

data SpngCtx

check :: IO CInt -> ExceptT String IO ()
check action = liftIO action >>= checkCode

checkCode :: CInt -> ExceptT String IO ()
checkCode rc = unless (rc == 0) $ liftIO (spngStrerror rc >>= peekCString) >>= throwE

foreign import ccall "spng.h spng_ctx_new" spngCtxNew :: CInt -> IO (Ptr SpngCtx)

foreign import ccall "spng.h spng_ctx_free" spngCtxFree :: Ptr SpngCtx -> IO ()

foreign import ccall "spng.h spng_strerror" spngStrerror :: CInt -> IO CString

foreign import ccall "spng.h spng_set_option" spngSetOption :: Ptr SpngCtx -> CInt -> CInt -> IO CInt

foreign import ccall "spng.h spng_set_ihdr" spngSetIhdr :: Ptr SpngCtx -> Ptr () -> IO CInt

foreign import ccall "spng.h spng_set_iccp" spngSetIccp :: Ptr SpngCtx -> Ptr () -> IO CInt

foreign import ccall "spng.h spng_encode_image" spngEncodeImage :: Ptr SpngCtx -> Ptr () -> CSize -> CInt -> CInt -> IO CInt

foreign import ccall "spng.h spng_get_png_buffer" spngGetPngBuffer :: Ptr SpngCtx -> Ptr CSize -> Ptr CInt -> IO (Ptr ())
