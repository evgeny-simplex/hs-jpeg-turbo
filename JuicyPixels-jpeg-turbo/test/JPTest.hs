{-# OPTIONS_GHC -Wno-orphans #-}

module JPTest where

import Codec.Picture (Image(..), PixelRGB8(..), PixelRGBA8(..), PixelYA8(..), decodeJpeg, dynamicMap, generateImage)
import Codec.Picture.JPEGTurbo qualified as JT
import Control.Exception (ErrorCall(..), try)
import Control.Monad (forM_)
import Data.Bits (finiteBitSize, xor)
import Data.ByteString qualified as B
import Data.Word (Word64, Word8)
import Test.Tasty.HUnit (Assertion, assertBool, assertFailure, (@?=))
import TurboJPEG2 qualified as TJ2

instance JT.EncodableRGB PixelRGBA8 where
  jtPixelFormat _ = TJ2.TJPF_RGBA

instance JT.EncodableRGB PixelYA8 where
  jtPixelFormat _ = TJ2.TJPF_UNKNOWN

unit_rgb :: IO ()
unit_rgb = do
  decoded <- JT.encodeRGB 1 Nothing image >>= either error pure . decodeJpeg
  (dynamicMap imageWidth decoded, dynamicMap imageHeight decoded) @?= (imageWidth image, imageHeight image)

unit_rgbaLength :: IO ()
unit_rgbaLength = do
  encoded <- JT.encodeRGB 100 Nothing rgba
  assertBool "RGBA image encoded" (not (B.null encoded))
  assertRejected "encodeRGB: invalid image data length" $ JT.encodeRGB 100 Nothing (rgba {imageWidth = imageWidth rgba + 1} :: Image PixelRGBA8)
  where
    rgba = generateImage (\x y -> PixelRGBA8 (fromIntegral x) (fromIntegral y) (fromIntegral (x + y)) 255) 37 23

unit_shortBuffer :: IO ()
unit_shortBuffer = assertRejected "encodeRGB: invalid image data length" $ JT.encodeRGB 1 Nothing (image {imageHeight = imageHeight image + 1} :: Image PixelRGB8)

unit_badQuality :: IO ()
unit_badQuality = forM_ ([-1, 101] ++ [2 ^ (32 :: Int) + 50 | finiteBitSize (0 :: Int) > 32]) \q -> assertRejected "encodeRGB: invalid quality" $ JT.encodeRGB q Nothing image

unit_maxDimension :: IO ()
unit_maxDimension = forM_ [(65500, 1), (1, 65500)] \(w, h) -> do
  decoded <- JT.encodeRGB 1 Nothing (blank w h) >>= either error pure . decodeJpeg
  (dynamicMap imageWidth decoded, dynamicMap imageHeight decoded) @?= (w, h)

unit_wideImage :: IO ()
unit_wideImage = assertRejected "encodeRGB: invalid image dimensions" $ JT.encodeRGB 100 Nothing (blank 65501 1)

unit_tallImage :: IO ()
unit_tallImage = assertRejected "encodeRGB: invalid image dimensions" $ JT.encodeRGB 100 Nothing (blank 1 65501)

unit_unknownPixelFormat :: IO ()
unit_unknownPixelFormat = assertRejected "encodeRGB: unknown pixel format" $ JT.encodeRGB 100 Nothing (generateImage (\_ _ -> PixelYA8 0 255) 2 2)

unit_sameAsMozjpeg415 :: IO ()
unit_sameAsMozjpeg415 = do
  jpegs <- sequence [JT.encodeRGB 50 Nothing gradient, JT.encodeRGB 20 Nothing texture, JT.encodeRGB 85 Nothing texture]
  map (\jpeg -> (B.length jpeg, fnv1a jpeg)) jpegs @?= [(421, 671102332627477552), (7518, 926183756610730380), (38918, 3582522977617396525)]
  where
    texture = generateImage (\x y -> PixelRGB8 (fromIntegral (x * y)) (fromIntegral (x * 3 + y * 7)) (fromIntegral ((x * x + y * y) `div` 16))) 320 240
    fnv1a = B.foldl' (\h b -> (h `xor` fromIntegral b) * 1099511628211) (14695981039346656037 :: Word64)

unit_iccProfile :: IO ()
unit_iccProfile = do
  plain <- JT.encodeRGB 90 Nothing image
  readIccProfile plain @?= ""
  forM_ [1, 65519, 65520, 255 * 65519] \size -> do
    let profile = fst $ B.unfoldrN size (\b -> Just (b, b + 1)) (0 :: Word8)
    jpeg <- JT.encodeRGB 90 (Just profile) image
    readIccProfile jpeg @?= profile
    let app2 = markerOffset "\xFF\xE2" jpeg
        markers = (size + 65518) `div` 65519
    B.take app2 jpeg <> B.drop (app2 + size + 18 * markers) jpeg @?= plain
  forM_ [0, 255 * 65519 + 1] \size ->
    assertRejected "encodeRGB: invalid ICC profile length" $ JT.encodeRGB 90 (Just (B.replicate size 0)) image

-- TODO: unit_rgba etc
-- TODO: unit_yuv

readIccProfile :: B.ByteString -> B.ByteString
readIccProfile jpeg = B.concat [B.drop 14 payload | (0xE2, payload) <- segments (B.drop 2 jpeg), "ICC_PROFILE\0" `B.isPrefixOf` payload]
  where
    segments s
      | B.length s < 4 || B.index s 0 /= 0xFF || B.index s 1 == 0xDA = []
      | otherwise = (B.index s 1, B.take (size s - 2) (B.drop 4 s)) : segments (B.drop (2 + size s) s)
    size s = fromIntegral (B.index s 2) * 256 + fromIntegral (B.index s 3)

markerOffset :: B.ByteString -> B.ByteString -> Int
markerOffset marker = B.length . fst . B.breakSubstring marker

image :: Image PixelRGB8
image = generateImage (\x y -> PixelRGB8 (fromIntegral x) (fromIntegral y) (fromIntegral (x * y))) 37 23

gradient :: Image PixelRGB8
gradient = generateImage (\x y -> PixelRGB8 (fromIntegral (x * 6)) (fromIntegral (y * 10)) (fromIntegral ((x + y) * 4))) 37 23

blank :: Int -> Int -> Image PixelRGB8
blank = generateImage (\_ _ -> PixelRGB8 0 0 0)

assertRejected :: String -> IO a -> Assertion
assertRejected expected action =
  try action >>= \case
    Left (ErrorCall e) -> e @?= expected
    Right _ -> assertFailure "accepted"
