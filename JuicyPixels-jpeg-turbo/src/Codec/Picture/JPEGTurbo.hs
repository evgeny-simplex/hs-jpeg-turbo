module Codec.Picture.JPEGTurbo
  ( encodeRGB
  , EncodableRGB(..)
  ) where

import Codec.Picture (Image(..), Pixel, PixelBaseComponent, PixelRGB8)
import Control.Exception (finally)
import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe qualified as BU
import Data.Vector.Storable qualified as V
import Data.Word (Word8)
import Foreign (allocaBytes, castPtr, free, peek, with, nullPtr)
import Foreign.C.String (peekCString)
import MozJPEG qualified as Moz
import TurboJPEG2 qualified as TJ2

class (Pixel px, PixelBaseComponent px ~ Word8) => EncodableRGB px where
  jtPixelFormat :: Image px -> TJ2.TJPF

instance EncodableRGB PixelRGB8 where
  jtPixelFormat _ = TJ2.TJPF_RGB

-- XXX: Use tjCompressFromYUV instead
-- instance EncodableRGB PixelYCbCr8 where
--   jtPixelFormat _ = TJ2.TJPF_RGB

encodeRGB :: EncodableRGB px => Int -> Maybe ByteString -> Image px -> IO ByteString
encodeRGB jpegQual iccProfile image@Image{imageWidth, imageHeight, imageData} = do
  unless (validDimension imageWidth && validDimension imageHeight) $ error "encodeRGB: invalid image dimensions"
  unless (toInteger (V.length imageData) == toInteger imageWidth * toInteger imageHeight * pixelSize) $ error "encodeRGB: invalid image data length"
  unless (0 <= jpegQual && jpegQual <= 100) $ error "encodeRGB: invalid quality"
  unless (all validProfile iccProfile) $ error "encodeRGB: invalid ICC profile length"
  V.unsafeWith imageData \bufPtr ->
    maybe ($ (nullPtr, 0)) BU.unsafeUseAsCStringLen iccProfile \(iccBuf, iccSize) ->
      with nullPtr \jpegBufPtr ->
        with 0 \jpegSizePtr ->
          allocaBytes Moz.jmsgLengthMax \errorBuf ->
            flip finally (peek jpegBufPtr >>= free) do
              rc <- Moz.jpegTurboEncode (castPtr bufPtr) (fromIntegral imageWidth) (fromIntegral imageHeight) pixelFormat (fromIntegral jpegQual) (castPtr iccBuf) (fromIntegral iccSize) jpegBufPtr jpegSizePtr errorBuf
              unless (rc == 0) $ peekCString errorBuf >>= error
              jpegBuf <- peek jpegBufPtr
              jpegSize <- peek jpegSizePtr
              B.packCStringLen (castPtr jpegBuf, fromIntegral jpegSize)
  where
    validDimension d = 1 <= d && d <= 65500
    validProfile profile = 1 <= B.length profile && B.length profile <= 255 * 65519
    pixelFormat = jtPixelFormat image
    pixelSize = maybe (error "encodeRGB: unknown pixel format") toInteger $ TJ2.tjPixelSize pixelFormat
